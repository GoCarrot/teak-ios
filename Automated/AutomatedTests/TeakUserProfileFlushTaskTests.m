#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#import "TeakConfiguration.h"
#import "TeakEvent.h"
#import "TeakHelpers.h"
#import "TeakRemoteConfiguration.h"
#import "TeakRequest+Internal.h"
#import "TeakSession.h"
#import "TeakUserProfile.h"
#import <Teak/Teak.h>

extern TeakSession* currentSession;
extern NSString* const currentSessionMutex;

static NSString* const ProfileFlushTaskName = @"io.teak.sdk.profileFlush";
// More blocks than GCD will start threads for.
static const int GlobalQueueBlockers = 128;

@interface Teak (ProfileFlushTaskTesting)
+ (dispatch_queue_t)operationQueue;
@end

@interface TeakSession (ProfileFlushTaskTesting)
@property (strong, atomic) TeakState* previousState;
@property (strong, nonatomic, readwrite) TeakRemoteConfiguration* remoteConfiguration;
+ (TeakSession*)currentSession;
- (BOOL)setState:(nonnull TeakState*)newState;
- (void)detachDeviceConfigurationObservers;
- (void)userProfileReceived:(nullable NSDictionary*)userProfile;
- (void)sendHeartbeat;
- (void)sendUserIdentifier;
+ (NSMutableArray*)whenUserIdIsReadyRunBlocks;
+ (NSMutableArray*)whenUserIdIsOrWasReadyRunInlineBlocks;
+ (void)whenUserIdIsOrWasReadyRunInline:(UserIdReadyBlock)block;
@end

@interface TeakUserProfile (ProfileFlushTaskTesting)
@property (strong, nonatomic) NSMutableDictionary* stringAttributes;
@end

// The heartbeat an identified session starts would ping the real server.
@interface TeakSession (ProfileFlushTaskHeartbeat)
- (void)flushTaskTest_sendHeartbeat;
@end

@implementation TeakSession (ProfileFlushTaskHeartbeat)
- (void)flushTaskTest_sendHeartbeat {
}
@end

// Test-only swizzles. -transmitSend: records the send instead of hitting the network, and reports it
// handed to the network unless a test says otherwise. The UIApplication ones call through to the real
// methods and track which profile-flush tasks are open.
static NSMutableArray<TeakRequestSend*>* flushTaskTest_transmits;
static BOOL flushTaskTest_transmitReachesNetwork;
static NSMutableSet<NSNumber*>* flushTaskTest_openTasks;

@interface TeakRequest (ProfileFlushTaskTesting)
- (BOOL)flushTaskTest_transmitSend:(TeakRequestSend*)send;
@end

@implementation TeakRequest (ProfileFlushTaskTesting)
- (BOOL)flushTaskTest_transmitSend:(TeakRequestSend*)send {
  @synchronized(flushTaskTest_transmits) {
    [flushTaskTest_transmits addObject:send];
  }
  if (!flushTaskTest_transmitReachesNetwork) return NO;
  send.task = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:@"https://example.invalid"]];
  return YES;
}
@end

@interface UIApplication (ProfileFlushTaskTesting)
- (UIBackgroundTaskIdentifier)flushTaskTest_beginBackgroundTaskWithName:(NSString*)name expirationHandler:(void (^)(void))handler;
- (void)flushTaskTest_endBackgroundTask:(UIBackgroundTaskIdentifier)task;
@end

@implementation UIApplication (ProfileFlushTaskTesting)
- (UIBackgroundTaskIdentifier)flushTaskTest_beginBackgroundTaskWithName:(NSString*)name expirationHandler:(void (^)(void))handler {
  // Swapped, so this calls the real method.
  UIBackgroundTaskIdentifier task = [self flushTaskTest_beginBackgroundTaskWithName:name expirationHandler:handler];
  if ([name isEqualToString:ProfileFlushTaskName] && task != UIBackgroundTaskInvalid) {
    @synchronized(flushTaskTest_openTasks) {
      [flushTaskTest_openTasks addObject:@(task)];
    }
  }
  return task;
}

- (void)flushTaskTest_endBackgroundTask:(UIBackgroundTaskIdentifier)task {
  @synchronized(flushTaskTest_openTasks) {
    [flushTaskTest_openTasks removeObject:@(task)];
  }
  [self flushTaskTest_endBackgroundTask:task];
}
@end

// Going to the background flushes a pending player-profile update. The app can suspend while that
// flush waits on operationQueue or is in flight, so a background task has to hold it awake until the
// send is done. Tests hold operationQueue so nothing but the task is keeping the app awake.
//
// A property the game sets around then has to go out too: in the flush if it was set before the
// session went Expiring, in its own send if it was set after.
@interface TeakUserProfileFlushTaskTests : XCTestCase
@property (strong, nonatomic) dispatch_semaphore_t operationQueueHold;
@property (strong, nonatomic) dispatch_semaphore_t globalQueueHold;
@property (strong, nonatomic) TeakRemoteConfiguration* configuredRemoteConfiguration;
@property (strong, nonatomic) NSDictionary* savedEndpointConfigurations;
@end

@implementation TeakUserProfileFlushTaskTests

+ (void)setUp {
  [super setUp];
  @try {
    [TeakConfiguration configureForAppId:@"test-app" andSecret:@"test-secret"];
  } @catch (NSException* exception) {
  }
}

+ (void)swapMethods {
  method_exchangeImplementations(class_getInstanceMethod([TeakRequest class], @selector(transmitSend:)),
                                 class_getInstanceMethod([TeakRequest class], @selector(flushTaskTest_transmitSend:)));
  method_exchangeImplementations(class_getInstanceMethod([UIApplication class], @selector(beginBackgroundTaskWithName:expirationHandler:)),
                                 class_getInstanceMethod([UIApplication class], @selector(flushTaskTest_beginBackgroundTaskWithName:expirationHandler:)));
  method_exchangeImplementations(class_getInstanceMethod([UIApplication class], @selector(endBackgroundTask:)),
                                 class_getInstanceMethod([UIApplication class], @selector(flushTaskTest_endBackgroundTask:)));
  method_exchangeImplementations(class_getInstanceMethod([TeakSession class], @selector(sendHeartbeat)),
                                 class_getInstanceMethod([TeakSession class], @selector(flushTaskTest_sendHeartbeat)));
}

- (void)setUp {
  [super setUp];
  currentSession = nil;
  flushTaskTest_transmits = [NSMutableArray array];
  flushTaskTest_transmitReachesNetwork = YES;
  flushTaskTest_openTasks = [NSMutableSet set];
  // Blocks other tests left waiting would run against this test's session.
  @synchronized(currentSessionMutex) {
    [[TeakSession whenUserIdIsReadyRunBlocks] removeAllObjects];
    [[TeakSession whenUserIdIsOrWasReadyRunInlineBlocks] removeAllObjects];
  }
  [TeakUserProfileFlushTaskTests swapMethods];
}

- (void)tearDown {
  if (self.globalQueueHold != nil) [self releaseGlobalQueue];
  if (self.operationQueueHold != nil) [self releaseOperationQueue];
  dispatch_source_t heartbeat = [currentSession valueForKey:@"heartbeat"];
  if (heartbeat != nil) dispatch_source_cancel(heartbeat);
  NSSet<NSNumber*>* leftOpen;
  @synchronized(flushTaskTest_openTasks) {
    leftOpen = [flushTaskTest_openTasks copy];
  }
  for (NSNumber* task in leftOpen) {
    [[UIApplication sharedApplication] endBackgroundTask:task.unsignedIntegerValue];
  }
  [TeakUserProfileFlushTaskTests swapMethods];
  [self.configuredRemoteConfiguration setValue:self.savedEndpointConfigurations forKey:@"endpointConfigurations"];
  [currentSession detachDeviceConfigurationObservers];
  if (currentSession != nil) [TeakEvent removeEventHandler:currentSession];
  currentSession = nil;
  [super tearDown];
}

#pragma mark - Helpers

// A session whose profile has one attribute. The batch timer is long, so a change stays pending
// until something sends it.
- (TeakUserProfile*)profileForSession:(TeakSession*)session blackhole:(BOOL)blackhole {
  self.configuredRemoteConfiguration = session.remoteConfiguration;
  self.savedEndpointConfigurations = session.remoteConfiguration.endpointConfigurations;
  [session.remoteConfiguration setValue:@{kTeakHostname : @{@"/me/profile" : @{@"blackhole" : @(blackhole)}}}
                                 forKey:@"endpointConfigurations"];
  [session userProfileReceived:@{
    @"string_attributes" : @{@"level" : [NSNull null]},
    @"number_attributes" : @{@"coins" : [NSNull null]},
    @"context" : @"test-context"
  }];
  TeakUserProfile* profile = session.userProfile;
  profile.batch.time = 600.0f;
  return profile;
}

- (void)setPendingUpdate:(TeakUserProfile*)profile value:(NSString*)value {
  [profile setStringAttribute:value forKey:@"level"];
  [self drainOperationQueue];
}

- (void)drainOperationQueue {
  dispatch_sync([Teak operationQueue], ^{
                });
}

// Takes the session Expiring with operationQueue held, checks the flush's task is open while it
// waits there, then lets the flush run.
- (void)flushOnExpiring:(TeakSession*)session {
  [self holdOperationQueue];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([self openTaskCount], 1u, @"no background task was open while the flush waited on operationQueue");
  [self releaseOperationQueue];
}

- (void)holdOperationQueue {
  dispatch_semaphore_t hold = dispatch_semaphore_create(0);
  self.operationQueueHold = hold;
  dispatch_async([Teak operationQueue], ^{
    dispatch_semaphore_wait(hold, DISPATCH_TIME_FOREVER);
  });
}

// Runs everything queued behind the hold.
- (void)releaseOperationQueue {
  dispatch_semaphore_signal(self.operationQueueHold);
  self.operationQueueHold = nil;
  [self drainOperationQueue];
}

// Parks a wait on every thread the default global queue will start, so nothing dispatched there
// runs until it's released.
- (void)holdGlobalQueue {
  dispatch_semaphore_t hold = dispatch_semaphore_create(0);
  self.globalQueueHold = hold;
  dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
  for (int i = 0; i < GlobalQueueBlockers; i++) {
    dispatch_async(queue, ^{
      dispatch_semaphore_wait(hold, DISPATCH_TIME_FOREVER);
    });
  }
  dispatch_semaphore_t probe = dispatch_semaphore_create(0);
  dispatch_async(queue, ^{
    dispatch_semaphore_signal(probe);
  });
  XCTAssertNotEqual(dispatch_semaphore_wait(probe, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)), 0,
                    @"the global queue isn't held");
}

- (void)releaseGlobalQueue {
  for (int i = 0; i < GlobalQueueBlockers; i++) {
    dispatch_semaphore_signal(self.globalQueueHold);
  }
  self.globalQueueHold = nil;
}

// Takes a session with a profile to UserIdentified, as the identify reply does.
- (void)identify:(TeakSession*)session {
  [session setValue:[TeakSession IdentifyingUser] forKey:@"currentState"];
  XCTAssertTrue([session setState:[TeakSession UserIdentified]]);
}

- (TeakSession*)identifiedSession {
  TeakSession* session = [TeakSession currentSession];
  [self profileForSession:session blackhole:NO];
  // A held callback running shows the identify's drain is done.
  XCTestExpectation* drained = [self expectationWithDescription:@"held callbacks drained"];
  [TeakSession whenUserIdIsReadyRun:^(TeakSession* ready) {
    [drained fulfill];
  }];
  [self identify:session];
  [self waitForExpectations:@[ drained ] timeout:5.0];
  return session;
}

- (void)setLevel:(NSString*)level {
  [[[Teak alloc] init] setStringAttribute:level forKey:@"level"];
}

- (void)setCoins:(double)coins {
  [[[Teak alloc] init] setNumericAttribute:coins forKey:@"coins"];
}

- (BOOL)waitUntil:(BOOL (^)(void))condition {
  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
  while ([deadline timeIntervalSinceNow] > 0) {
    @autoreleasepool {
      if (condition()) return YES;
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }
  return condition();
}

// Lets work that was stuck behind the global queue, and what it queues, run.
- (void)settle {
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
  [self drainOperationQueue];
}

// Returns once `block` has run, saying whether it ran on the main thread or with currentSessionMutex
// held. Both are NO for a block handed to another queue.
- (UserIdReadyBlock)recordingBlock:(NSMutableArray<NSString*>*)ran name:(NSString*)name {
  return ^(TeakSession* session) {
    dispatch_semaphore_t locked = dispatch_semaphore_create(0);
    dispatch_async(dispatch_queue_create("flushTaskTest.mutexProbe", NULL), ^{
      @synchronized(currentSessionMutex) {
        dispatch_semaphore_signal(locked);
      }
    });
    BOOL underMutex = dispatch_semaphore_wait(locked, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0;
    NSString* entry = [NSString stringWithFormat:@"%@ main=%d mutex=%d", name, [NSThread isMainThread], underMutex];
    @synchronized(ran) {
      [ran addObject:entry];
    }
  };
}

- (NSArray<NSString*>*)sorted:(NSMutableArray<NSString*>*)ran {
  @synchronized(ran) {
    return [ran sortedArrayUsingSelector:@selector(compare:)];
  }
}

- (NSUInteger)openTaskCount {
  @synchronized(flushTaskTest_openTasks) {
    return flushTaskTest_openTasks.count;
  }
}

- (NSUInteger)transmitCount {
  @synchronized(flushTaskTest_transmits) {
    return flushTaskTest_transmits.count;
  }
}

- (TeakRequestSend*)lastTransmit {
  @synchronized(flushTaskTest_transmits) {
    return flushTaskTest_transmits.lastObject;
  }
}

- (void)replyTo:(TeakRequestSend*)send {
  [send.request response:nil payload:@{} withError:nil forSend:send];
}

// Flushes a pending update on Expiring, then fails the attempt with no reply, which schedules a
// retry. Returns once the retry is scheduled.
- (TeakRequestSend*)flushSendWaitingToRetry {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];

  TeakRequestSend* send = [self lastTransmit];
  NSError* timedOut = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
  [send.request response:nil payload:@{} withError:timedOut forSend:send];
  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
  while (send.socketErrorRetries == 0 && [deadline timeIntervalSinceNow] > 0) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
  }
  XCTAssertEqual(send.socketErrorRetries, 1u, @"the failed attempt wasn't scheduled for a retry");
  return send;
}

- (BOOL)waitForNoOpenTasks {
  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
  while ([deadline timeIntervalSinceNow] > 0) {
    @autoreleasepool {
      if ([self openTaskCount] == 0) return YES;
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }
  return [self openTaskCount] == 0;
}

#pragma mark - Tests

- (void)testPendingUpdateHoldsTaskUntilItsReply {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];
  XCTAssertEqual([self transmitCount], 1u, @"the pending update was not sent");
  XCTAssertEqual([self openTaskCount], 1u, @"the task ended while the profile send was in flight");

  [self replyTo:[self lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the profile send completed");
}

- (void)testNothingPendingEndsTask {
  TeakSession* session = [TeakSession currentSession];
  [self profileForSession:session blackhole:NO];

  [self flushOnExpiring:session];
  XCTAssertEqual([self transmitCount], 0u);
  XCTAssertEqual([self openTaskCount], 0u, @"the task was left open with nothing to send");
}

// The earlier send carries the last update, so with nothing pending the flush waits on it.
- (void)testNothingPendingWaitsOnSendInFlight {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setPendingUpdate:profile value:@"5"];
  [profile send];
  [self drainOperationQueue];
  XCTAssertEqual([self transmitCount], 1u);

  [self flushOnExpiring:session];
  XCTAssertEqual([self transmitCount], 1u);
  XCTAssertEqual([self openTaskCount], 1u, @"the task ended while the earlier send was still in flight");

  [self replyTo:[self lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the earlier send completed");
}

// A write after the flush sends itself. That newer send cancels the flush's send and carries its
// data, so the flush's task moves to the newer send, alongside its own.
- (void)testSupersedingSendKeepsTaskUntilItsReply {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];
  TeakRequestSend* flush = [self lastTransmit];

  [self setPendingUpdate:profile value:@"6"];
  [self drainOperationQueue];
  XCTAssertEqual([self transmitCount], 2u);
  XCTAssertTrue(flush.cancelled);
  XCTAssertEqual([self openTaskCount], 2u, @"the flush's task ended when its send was superseded");

  [self replyTo:[self lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the superseding send completed");
}

// A send with nothing of its own to wait on still takes over the task of the send it cancels.
- (void)testSendAfterResumeKeepsFlushTaskUntilItsReply {
  TeakSession* session = [self identifiedSession];
  TeakUserProfile* profile = session.userProfile;
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];
  TeakRequestSend* flush = [self lastTransmit];

  XCTAssertTrue([session setState:[TeakSession UserIdentified]]);
  [self setPendingUpdate:profile value:@"6"];
  [profile send];
  [self drainOperationQueue];
  XCTAssertEqual([self transmitCount], 2u);
  XCTAssertTrue(flush.cancelled);
  XCTAssertEqual([self openTaskCount], 1u, @"the flush's task ended when its send was superseded");

  [self replyTo:[self lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the superseding send completed");
}

// A failed attempt that gets retried isn't the end of the send, so the task stays open while the
// retry waits. Cancelling the send then means no reply will come.
- (void)testTaskStaysOpenAcrossRetryWaitAndEndsOnCancel {
  TeakRequestSend* send = [self flushSendWaitingToRetry];
  XCTAssertEqual([self openTaskCount], 1u, @"the task ended while the send waited to retry");

  [send cancel];
  XCTAssertEqual([self openTaskCount], 0u, @"cancelling the send while it waited to retry left its task open");
}

// A retry that never reaches the network has nothing left to wait for.
- (void)testRetryThatNeverReachesTheNetworkEndsTask {
  [self flushSendWaitingToRetry];
  flushTaskTest_transmitReachesNetwork = NO;

  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the retry failed to send");
  XCTAssertEqual([self transmitCount], 2u, @"the retry didn't run");
}

- (void)testBlackholedSendEndsTask {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:YES];
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];

  XCTAssertEqual([self transmitCount], 0u);
  XCTAssertEqual([self openTaskCount], 0u, @"the task was left open for a blackholed send");
}

- (void)testSendThatNeverReachesTheNetworkEndsTask {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setPendingUpdate:profile value:@"5"];
  flushTaskTest_transmitReachesNetwork = NO;

  [self flushOnExpiring:session];

  XCTAssertEqual([self transmitCount], 1u);
  XCTAssertEqual([self openTaskCount], 0u, @"the task was left open for a send that never reached the network");
}

#pragma mark - Writes around backgrounding

- (void)testPropertiesSetJustBeforeExpiringAreInTheFlush {
  TeakSession* session = [self identifiedSession];
  [self holdGlobalQueue];

  [self setLevel:@"5"];
  [self setCoins:7];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  [self drainOperationQueue];

  XCTAssertEqual([self transmitCount], 1u, @"the flush had nothing to send");
  NSDictionary* payload = [self lastTransmit].payload;
  XCTAssertEqualObjects(payload[@"string_attributes"][@"level"], @"5");
  XCTAssertEqualObjects(payload[@"number_attributes"][@"coins"], @7);
}

// Writes waiting on operationQueue when the first of them asks to be sent go out together.
- (void)testPropertiesSetWhileExpiringAreSentUnderATask {
  TeakSession* session = [self identifiedSession];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  [self drainOperationQueue];
  XCTAssertEqual([self transmitCount], 0u);

  [self holdOperationQueue];
  [self setLevel:@"5"];
  [self setCoins:7];
  [self releaseOperationQueue];
  [self drainOperationQueue];

  XCTAssertEqual([self transmitCount], 1u);
  NSDictionary* payload = [self lastTransmit].payload;
  XCTAssertEqualObjects(payload[@"string_attributes"][@"level"], @"5");
  XCTAssertEqualObjects(payload[@"number_attributes"][@"coins"], @7);
  XCTAssertGreaterThan([self openTaskCount], 0u, @"no background task was held over the send");

  [self replyTo:[self lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"a task was left open after the send completed");
}

// Expiring a session flushes nothing more, so a write still queued then has to send itself.
- (void)testPropertyStillQueuedWhenTheSessionExpiresIsSent {
  TeakSession* session = [self identifiedSession];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  [self drainOperationQueue];

  [self holdOperationQueue];
  [self setLevel:@"5"];
  XCTAssertTrue([session setState:[TeakSession Expired]]);
  [self releaseOperationQueue];
  [self drainOperationQueue];

  XCTAssertEqual([self transmitCount], 1u);
  XCTAssertEqualObjects([self lastTransmit].payload[@"string_attributes"][@"level"], @"5");
}

- (void)testNewWriteDoesNotOvertakeOneHeldForIdentify {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setLevel:@"held"];

  // The identify's drain is stuck on the global queue, so the held write is still waiting.
  [self holdGlobalQueue];
  [self identify:session];
  [self setLevel:@"new"];
  [self releaseGlobalQueue];
  [self settle];

  XCTAssertEqualObjects(profile.stringAttributes[@"level"], @"new");
}

- (void)testHeldBlocksRunInTheOrderTheyWereAdded {
  TeakSession* session = [TeakSession currentSession];
  [self profileForSession:session blackhole:NO];
  NSMutableArray<NSString*>* ran = [NSMutableArray array];
  [TeakSession whenUserIdIsOrWasReadyRunInline:^(TeakSession* ready) {
    [NSThread sleepForTimeInterval:0.1];
    @synchronized(ran) {
      [ran addObject:@"first"];
    }
  }];
  [TeakSession whenUserIdIsOrWasReadyRunInline:^(TeakSession* ready) {
    @synchronized(ran) {
      [ran addObject:@"second"];
    }
  }];
  XCTAssertEqual(ran.count, 0u, @"a block ran before the user was identified");

  [self identify:session];

  XCTAssertTrue([self waitUntil:^BOOL {
    @synchronized(ran) {
      return ran.count == 2;
    }
  }]);
  XCTAssertEqualObjects(ran, (@[ @"first", @"second" ]));
}

// A session whose /users.json request is out. Returns that send.
- (TeakRequestSend*)identifyInFlightFor:(TeakSession*)session {
  [self profileForSession:session blackhole:NO];
  [session.remoteConfiguration setValue:@{kTeakHostname : @{@"/me/profile" : @{@"batch" : @{@"time" : @600}}}}
                                 forKey:@"endpointConfigurations"];
  XCTAssertTrue([session setState:[TeakSession Configured]]);
  [session setValue:@"test-player" forKey:@"userId"];
  [session sendUserIdentifier];
  return [self lastTransmit];
}

- (void)replyToIdentify:(TeakRequestSend*)identify {
  [identify.request response:nil
                     payload:@{@"user_profile" : @{@"string_attributes" : @{@"level" : [NSNull null]}, @"number_attributes" : @{}, @"context" : @"test-context"}}
                   withError:nil
                     forSend:identify];
}

// An identify reply that arrives while Expiring causes no transition, so it has to run the held
// write itself, or the write waits for the next foreground.
- (void)testWriteHeldForIdentifyIsSentWhenTheReplyArrivesWhileExpiring {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* identify = [self identifyInFlightFor:session];

  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  [self setLevel:@"5"];
  [self drainOperationQueue];
  XCTAssertEqual([self transmitCount], 1u);

  [self replyToIdentify:identify];

  XCTAssertTrue([self waitUntil:^BOOL {
    return [self transmitCount] == 2;
  }], @"the held write wasn't sent");
  XCTAssertEqualObjects([self lastTransmit].payload[@"string_attributes"][@"level"], @"5");
  XCTAssertEqual([self openTaskCount], 1u, @"no background task was held over the send");

  [self replyTo:[self lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the send completed");
}

// The app returns to the foreground, which holds currentSessionMutex, just as the reply arrives.
- (void)testReturningToForegroundAsTheIdentifyReplyArrivesEndsIdentified {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* identify = [self identifyInFlightFor:session];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);

  @synchronized(currentSessionMutex) {
    [self replyToIdentify:identify];
    // Long enough for the reply to reach the lock.
    [NSThread sleepForTimeInterval:0.3];
    XCTAssertTrue([session setState:session.previousState]);
  }

  XCTAssertTrue([self waitUntil:^BOOL {
    return session.currentState == [TeakSession UserIdentified];
  }], @"the session was left %@", session.currentState.name);
}

- (void)testNewWriteWhileExpiringDoesNotLoseToOneWaitingOnTheDrain {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setLevel:@"older"];

  [self holdGlobalQueue];
  [self identify:session];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  [self setLevel:@"newer"];
  [self releaseGlobalQueue];
  [self settle];

  XCTAssertEqualObjects(profile.stringAttributes[@"level"], @"newer");
}

#pragma mark - Other deferred callbacks

- (void)testOnlyOrWasCallbacksRunWhileExpiring {
  TeakSession* session = [self identifiedSession];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  NSMutableArray<NSString*>* ran = [NSMutableArray array];

  [TeakSession whenUserIdIsReadyRun:[self recordingBlock:ran name:@"ready"]];
  [TeakSession whenUserIdIsOrWasReadyRun:[self recordingBlock:ran name:@"orWas"]];
  // A property write running now must not release the callback that's waiting.
  [self setLevel:@"5"];
  [self settle];
  XCTAssertEqualObjects([self sorted:ran], (@[ @"orWas main=0 mutex=0" ]));

  XCTAssertTrue([session setState:[TeakSession UserIdentified]]);
  XCTAssertTrue([self waitUntil:^BOOL {
    return [self sorted:ran].count == 2;
  }]);
  XCTAssertEqualObjects([self sorted:ran], (@[ @"orWas main=0 mutex=0", @"ready main=0 mutex=0" ]));
}

@end
