#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#import "TeakConfiguration.h"
#import "TeakEvent.h"
#import "TeakHelpers.h"
#import "TeakRemoteConfiguration.h"
#import "TeakRequest+Internal.h"
#import "TeakSession.h"
#import "TeakSessionFixtures.h"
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

+ (void)swapHeartbeat {
  method_exchangeImplementations(class_getInstanceMethod([TeakSession class], @selector(sendHeartbeat)),
                                 class_getInstanceMethod([TeakSession class], @selector(flushTaskTest_sendHeartbeat)));
}

- (void)setUp {
  [super setUp];
  currentSession = nil;
  [TeakTransmitRecorder startRecording];
  // Blocks other tests left waiting would run against this test's session.
  @synchronized(currentSessionMutex) {
    [[TeakSession whenUserIdIsReadyRunBlocks] removeAllObjects];
    [[TeakSession whenUserIdIsOrWasReadyRunInlineBlocks] removeAllObjects];
  }
  [TeakUserProfileFlushTaskTests swapHeartbeat];
  [TeakBackgroundTaskTracker startTrackingTasksNamed:ProfileFlushTaskName];
}

- (void)tearDown {
  if (self.globalQueueHold != nil) [self releaseGlobalQueue];
  if (self.operationQueueHold != nil) [self releaseOperationQueue];
  [TeakBackgroundTaskTracker stopTracking];
  [TeakTransmitRecorder stopRecording];
  dispatch_source_t heartbeat = [currentSession valueForKey:@"heartbeat"];
  if (heartbeat != nil) dispatch_source_cancel(heartbeat);
  [TeakUserProfileFlushTaskTests swapHeartbeat];
  [self.configuredRemoteConfiguration setValue:self.savedEndpointConfigurations forKey:@"endpointConfigurations"];
  [currentSession detachDeviceConfigurationObservers];
  if (currentSession != nil) [TeakEvent removeEventHandler:currentSession];
  currentSession = nil;
  [super tearDown];
}

#pragma mark - Helpers

// A session whose profile has one attribute. The batch timer is long, so a change stays pending
// until something sends it. A failed send retries once, after 1.5 seconds.
- (TeakUserProfile*)profileForSession:(TeakSession*)session blackhole:(BOOL)blackhole {
  self.configuredRemoteConfiguration = session.remoteConfiguration;
  self.savedEndpointConfigurations = session.remoteConfiguration.endpointConfigurations;
  [session.remoteConfiguration setValue:@{kTeakHostname : @{@"/me/profile" : @{@"blackhole" : @(blackhole), @"retry" : @{@"times" : @[ @1.5 ], @"jitter" : @0}}}}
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
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"no background task was open while the flush waited on operationQueue");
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

  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];
  NSError* timedOut = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
  [send.request response:nil payload:@{} withError:timedOut forSend:send];
  TeakTestWaitUntil(5.0, ^{ return (BOOL)(send.retries > 0); });
  XCTAssertEqual(send.retries, 1u, @"the failed attempt wasn't scheduled for a retry");
  return send;
}

- (BOOL)waitForNoOpenTasks {
  return TeakTestWaitUntil(5.0, ^{ return (BOOL)([TeakBackgroundTaskTracker openTaskCount] == 0); });
}

#pragma mark - Tests

- (void)testPendingUpdateHoldsTaskUntilItsReply {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u, @"the pending update was not sent");
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"the task ended while the profile send was in flight");

  [self replyTo:[TeakTransmitRecorder lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the profile send completed");
}

- (void)testNothingPendingEndsTask {
  TeakSession* session = [TeakSession currentSession];
  [self profileForSession:session blackhole:NO];

  [self flushOnExpiring:session];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 0u);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 0u, @"the task was left open with nothing to send");
}

// Every completion handler waiting on a send runs once that send is done, in the order they were added,
// including those a superseding send took over.
- (void)testEveryWaitingCompletionRunsInOrder {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  NSMutableArray<NSString*>* ran = [NSMutableArray array];
  dispatch_block_t (^record)(NSString*) = ^(NSString* name) {
    return ^{
      @synchronized(ran) {
        [ran addObject:name];
      }
    };
  };

  [self setPendingUpdate:profile value:@"5"];
  [profile sendWithCompletionHandler:record(@"first")];
  [profile sendWithCompletionHandler:record(@"second")];
  [self drainOperationQueue];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u, @"a send with nothing pending went out");

  [self setPendingUpdate:profile value:@"6"];
  [profile sendWithCompletionHandler:record(@"third")];
  [self drainOperationQueue];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 2u);
  @synchronized(ran) {
    XCTAssertEqualObjects(ran, @[], @"a completion handler ran before its send was done");
  }

  [self replyTo:[TeakTransmitRecorder lastTransmit]];
  TeakTestWaitUntil(5.0, ^{
    @synchronized(ran) {
      return (BOOL)(ran.count == 3);
    }
  });
  @synchronized(ran) {
    XCTAssertEqualObjects(ran, (@[ @"first", @"second", @"third" ]));
  }
}

// A send with nothing of its own to wait on still takes over the task of the send it cancels.
- (void)testSendAfterResumeKeepsFlushTaskUntilItsReply {
  TeakSession* session = [self identifiedSession];
  TeakUserProfile* profile = session.userProfile;
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];
  TeakRequestSend* flush = [TeakTransmitRecorder lastTransmit];

  XCTAssertTrue([session setState:[TeakSession UserIdentified]]);
  [self setPendingUpdate:profile value:@"6"];
  [profile send];
  [self drainOperationQueue];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 2u);
  XCTAssertTrue(flush.cancelled);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"the flush's task ended when its send was superseded");

  [self replyTo:[TeakTransmitRecorder lastTransmit]];
  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the superseding send completed");
}

// A failed attempt that gets retried isn't the end of the send, so the task stays open while the
// retry waits. Cancelling the send then means no reply will come.
- (void)testTaskStaysOpenAcrossRetryWaitAndEndsOnCancel {
  TeakRequestSend* send = [self flushSendWaitingToRetry];
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"the task ended while the send waited to retry");

  [send cancel];
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 0u, @"cancelling the send while it waited to retry left its task open");
}

// A retry that never reaches the network has nothing left to wait for.
- (void)testRetryThatNeverReachesTheNetworkEndsTask {
  [self flushSendWaitingToRetry];
  [TeakTransmitRecorder setTransmitsReachNetwork:NO];

  XCTAssertTrue([self waitForNoOpenTasks], @"the task was left open after the retry failed to send");
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 2u, @"the retry didn't run");
}

- (void)testBlackholedSendEndsTask {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:YES];
  [self setPendingUpdate:profile value:@"5"];

  [self flushOnExpiring:session];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 0u);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 0u, @"the task was left open for a blackholed send");
}

- (void)testSendThatNeverReachesTheNetworkEndsTask {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* profile = [self profileForSession:session blackhole:NO];
  [self setPendingUpdate:profile value:@"5"];
  [TeakTransmitRecorder setTransmitsReachNetwork:NO];

  [self flushOnExpiring:session];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 0u, @"the task was left open for a send that never reached the network");
}

#pragma mark - Writes around backgrounding

- (void)testPropertiesSetJustBeforeExpiringAreInTheFlush {
  TeakSession* session = [self identifiedSession];
  [self holdGlobalQueue];

  [self setLevel:@"5"];
  [self setCoins:7];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  [self drainOperationQueue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u, @"the flush had nothing to send");
  NSDictionary* payload = [TeakTransmitRecorder lastTransmit].payload;
  XCTAssertEqualObjects(payload[@"string_attributes"][@"level"], @"5");
  XCTAssertEqualObjects(payload[@"number_attributes"][@"coins"], @7);
}

// Writes waiting on operationQueue when the first of them asks to be sent go out together.
- (void)testPropertiesSetWhileExpiringAreSentUnderATask {
  TeakSession* session = [self identifiedSession];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  [self drainOperationQueue];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 0u);

  [self holdOperationQueue];
  [self setLevel:@"5"];
  [self setCoins:7];
  [self releaseOperationQueue];
  [self drainOperationQueue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u);
  NSDictionary* payload = [TeakTransmitRecorder lastTransmit].payload;
  XCTAssertEqualObjects(payload[@"string_attributes"][@"level"], @"5");
  XCTAssertEqualObjects(payload[@"number_attributes"][@"coins"], @7);
  XCTAssertGreaterThan([TeakBackgroundTaskTracker openTaskCount], 0u, @"no background task was held over the send");

  [self replyTo:[TeakTransmitRecorder lastTransmit]];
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

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u);
  XCTAssertEqualObjects([TeakTransmitRecorder lastTransmit].payload[@"string_attributes"][@"level"], @"5");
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

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    @synchronized(ran) {
      return ran.count == 2;
    }
  }));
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
  return [TeakTransmitRecorder lastTransmit];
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
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u);

  [self replyToIdentify:identify];

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return [TeakTransmitRecorder transmitCount] == 2;
  }), @"the held write wasn't sent");
  XCTAssertEqualObjects([TeakTransmitRecorder lastTransmit].payload[@"string_attributes"][@"level"], @"5");
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"no background task was held over the send");

  [self replyTo:[TeakTransmitRecorder lastTransmit]];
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

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return session.currentState == [TeakSession UserIdentified];
  }), @"the session was left %@", session.currentState.name);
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
  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return [self sorted:ran].count == 2;
  }));
  XCTAssertEqualObjects([self sorted:ran], (@[ @"orWas main=0 mutex=0", @"ready main=0 mutex=0" ]));
}

@end
