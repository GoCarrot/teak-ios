#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#import "TeakConfiguration.h"
#import "TeakEvent.h"
#import "TeakHelpers.h"
#import "TeakRemoteConfiguration.h"
#import "TeakRequest+Internal.h"
#import "TeakSession.h"
#import <Teak/Teak.h>

extern TeakSession* currentSession;

@interface Teak (ReportTaskTesting)
+ (dispatch_queue_t)sessionReportQueue;
+ (void)setSessionReportQueue:(dispatch_queue_t)queue;
@end

@interface TeakSession (ReportTaskTesting)
@property (strong, atomic) NSString* serverSessionId;
@property (strong, nonatomic, readwrite) TeakRemoteConfiguration* remoteConfiguration;
@property (copy, atomic) void (^reportDurationClaimHook)(void);
+ (TeakSession*)currentSession;
- (BOOL)setState:(nonnull TeakState*)newState;
- (void)detachDeviceConfigurationObservers;
- (BOOL)resetReportDurationBlock;
@end

@interface TeakRequest (ReportTaskTesting)
- (BOOL)reportTaskTest_transmitSend:(TeakRequestSend*)send;
@end

// Test-only swizzles. -transmitSend: records the send instead of hitting the network. Like the real
// one it gives the send a task once it's handed to the network, unless a test says the transmit
// failed first (the real one reports such a failure and returns). The request and
// -response:payload:withError:forSend: are production code. The UIApplication ones call through to
// the real methods and track which /session_stop tasks are open.
static NSString* const SessionStopTaskName = @"io.teak.sdk.sessionStop";
static NSMutableArray<TeakRequestSend*>* reportTaskTest_transmits;
static BOOL reportTaskTest_transmitReachesNetwork;
static NSMutableSet<NSNumber*>* reportTaskTest_openTasks;

@implementation TeakRequest (ReportTaskTesting)
- (BOOL)reportTaskTest_transmitSend:(TeakRequestSend*)send {
  @synchronized(reportTaskTest_transmits) {
    [reportTaskTest_transmits addObject:send];
  }
  if (!reportTaskTest_transmitReachesNetwork) return NO;
  send.task = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:@"https://example.invalid"]];
  return YES;
}
@end

@interface UIApplication (ReportTaskTesting)
- (UIBackgroundTaskIdentifier)reportTaskTest_beginBackgroundTaskWithName:(NSString*)name expirationHandler:(void (^)(void))handler;
- (void)reportTaskTest_endBackgroundTask:(UIBackgroundTaskIdentifier)task;
@end

@implementation UIApplication (ReportTaskTesting)
- (UIBackgroundTaskIdentifier)reportTaskTest_beginBackgroundTaskWithName:(NSString*)name expirationHandler:(void (^)(void))handler {
  // Swapped, so this calls the real method.
  UIBackgroundTaskIdentifier task = [self reportTaskTest_beginBackgroundTaskWithName:name expirationHandler:handler];
  if ([name isEqualToString:SessionStopTaskName] && task != UIBackgroundTaskInvalid) {
    @synchronized(reportTaskTest_openTasks) {
      [reportTaskTest_openTasks addObject:@(task)];
    }
  }
  return task;
}

- (void)reportTaskTest_endBackgroundTask:(UIBackgroundTaskIdentifier)task {
  @synchronized(reportTaskTest_openTasks) {
    [reportTaskTest_openTasks removeObject:@(task)];
  }
  [self reportTaskTest_endBackgroundTask:task];
}
@end

// /session_stop is sent from the background queue, and the app can suspend as soon as it goes to the
// background. A background task has to hold it awake from the moment the session goes Expiring until
// the request is done. Each test holds the report queue suspended so nothing but the task is keeping
// the app awake.
@interface TeakSessionReportTaskTests : XCTestCase
@end

@implementation TeakSessionReportTaskTests

// -[TeakSession init] reads TeakConfiguration.configuration; seed it once (another test class may
// have configured it already).
+ (void)setUp {
  [super setUp];
  @try {
    [TeakConfiguration configureForAppId:@"test-app" andSecret:@"test-secret"];
  } @catch (NSException* exception) {
  }
}

+ (void)swapMethods {
  Class cls = [TeakRequest class];
  method_exchangeImplementations(class_getInstanceMethod(cls, @selector(transmitSend:)),
                                 class_getInstanceMethod(cls, @selector(reportTaskTest_transmitSend:)));
  method_exchangeImplementations(class_getInstanceMethod([UIApplication class], @selector(beginBackgroundTaskWithName:expirationHandler:)),
                                 class_getInstanceMethod([UIApplication class], @selector(reportTaskTest_beginBackgroundTaskWithName:expirationHandler:)));
  method_exchangeImplementations(class_getInstanceMethod([UIApplication class], @selector(endBackgroundTask:)),
                                 class_getInstanceMethod([UIApplication class], @selector(reportTaskTest_endBackgroundTask:)));
}

- (void)setUp {
  [super setUp];
  currentSession = nil;
  reportTaskTest_transmits = [NSMutableArray array];
  reportTaskTest_transmitReachesNetwork = YES;
  reportTaskTest_openTasks = [NSMutableSet set];
  [TeakSessionReportTaskTests swapMethods];
}

- (void)tearDown {
  NSSet<NSNumber*>* leftOpen;
  @synchronized(reportTaskTest_openTasks) {
    leftOpen = [reportTaskTest_openTasks copy];
  }
  for (NSNumber* task in leftOpen) {
    [[UIApplication sharedApplication] endBackgroundTask:task.unsignedIntegerValue];
  }
  [TeakSessionReportTaskTests swapMethods];
  [Teak setSessionReportQueue:nil];
  [currentSession detachDeviceConfigurationObservers];
  if (currentSession != nil) [TeakEvent removeEventHandler:currentSession];
  currentSession = nil;
  [super tearDown];
}

#pragma mark - Helpers

// A session with a server id, so going Expiring schedules /session_stop. Its report runs on a
// suspended queue until -releaseReportQueue:. `blackhole` keeps the request from being sent at all.
- (TeakSession*)sessionWithHeldReportQueue:(dispatch_queue_t*)outQueue
                                 blackhole:(BOOL)blackhole
                                 claimHook:(void (^)(TeakSession*))claimHook {
  dispatch_queue_t reportQueue = dispatch_queue_create("io.teak.test.reportTask", DISPATCH_QUEUE_SERIAL);
  dispatch_suspend(reportQueue);
  [Teak setSessionReportQueue:reportQueue];

  TeakSession* session = [TeakSession currentSession];
  session.serverSessionId = @"test-server-session";
  __weak TeakSession* weakSession = session;
  session.reportDurationClaimHook = ^{
    if (claimHook != nil) claimHook(weakSession);
  };
  [session.remoteConfiguration setValue:@{kTeakHostname : @{@"/session_stop" : @{@"blackhole" : @(blackhole)}}}
                                 forKey:@"endpointConfigurations"];
  *outQueue = reportQueue;
  return session;
}

// Runs the held report, and everything queued behind it.
- (void)releaseReportQueue:(dispatch_queue_t)queue {
  dispatch_resume(queue);
  dispatch_sync(queue, ^{
                });
}

- (BOOL)waitUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout {
  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
  while ([deadline timeIntervalSinceNow] > 0) {
    @autoreleasepool {
      if (condition()) return YES;
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }
  return condition();
}

- (NSUInteger)openTaskCount {
  @synchronized(reportTaskTest_openTasks) {
    return reportTaskTest_openTasks.count;
  }
}

- (TeakRequestSend*)lastTransmit {
  @synchronized(reportTaskTest_transmits) {
    return reportTaskTest_transmits.lastObject;
  }
}

- (NSUInteger)transmitCount {
  @synchronized(reportTaskTest_transmits) {
    return reportTaskTest_transmits.count;
  }
}

#pragma mark - Queue

// The global queues are singletons, so this is the default-QoS one and not the background or utility one.
- (void)testReportQueueIsDefaultQoS {
  [Teak setSessionReportQueue:nil];
  XCTAssertEqual([Teak sessionReportQueue], dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
}

#pragma mark - Task lifetime

// The task has to be open before the report runs: that's the only thing keeping the app awake while
// the report waits for the background queue.
- (void)testExpiringOpensBackgroundTaskBeforeReportRuns {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue blackhole:YES claimHook:nil];

  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([self openTaskCount], 1u, @"no background task was open while /session_stop waited on its queue");

  [self releaseReportQueue:queue];
}

// A report that sends nothing has no request to wait for, so the task ends as soon as the report
// has run, and is still open when the report is claimed.
- (void)testTaskEndsAfterReportWhenNothingIsInFlight {
  dispatch_queue_t queue = nil;
  __block int claims = 0;
  __block NSUInteger openAtClaim = 0;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue
                                                blackhole:YES
                                                claimHook:^(TeakSession* claiming) {
                                                  claims++;
                                                  openAtClaim = [self openTaskCount];
                                                }];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);

  [self releaseReportQueue:queue];

  XCTAssertEqual(claims, 1);
  XCTAssertEqual(openAtClaim, 1u, @"the task ended before the report was claimed");
  XCTAssertEqual([self transmitCount], 0u);
  XCTAssertEqual([self openTaskCount], 0u, @"the task was left open after the report ran");
}

// Handing the request to the network isn't the end of the report: the app can suspend with the
// request in flight. The task stays open until the request's reply comes back.
- (void)testTaskStaysOpenUntilTheStopRequestCompletes {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue blackhole:NO claimHook:nil];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);

  [self releaseReportQueue:queue];

  XCTAssertEqual([self transmitCount], 1u, @"/session_stop was not sent");
  XCTAssertEqual([self openTaskCount], 1u, @"the task ended while /session_stop was still in flight");

  TeakRequestSend* send = [self lastTransmit];
  [send.request response:nil payload:@{} withError:nil forSend:send];
  XCTAssertTrue([self waitUntil:^{ return (BOOL)([self openTaskCount] == 0); } timeout:5.0],
                @"the task was left open after /session_stop completed");
}

// The server session id can be cleared while the report waits on its queue, leaving nothing to
// send. The task ends when the report runs.
- (void)testTaskEndsWhenTheServerSessionIdIsGoneByTheTimeTheReportRuns {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue blackhole:NO claimHook:nil];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([self openTaskCount], 1u);
  session.serverSessionId = nil;

  [self releaseReportQueue:queue];

  XCTAssertEqual([self transmitCount], 0u, @"/session_stop was sent with no server session id");
  XCTAssertEqual([self openTaskCount], 0u, @"the task was left open with nothing to send");
}

// A send that fails before reaching the network is reported and returns, so no reply is coming. The
// task can't wait for one.
- (void)testTaskEndsWhenTheSendNeverReachesTheNetwork {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue blackhole:NO claimHook:nil];
  reportTaskTest_transmitReachesNetwork = NO;
  XCTAssertTrue([session setState:[TeakSession Expiring]]);

  [self releaseReportQueue:queue];

  XCTAssertEqual([self transmitCount], 1u, @"/session_stop was not attempted");
  XCTAssertEqual([self openTaskCount], 0u, @"the task was left open for a send that never reached the network");
}

// Returning to the game cancels the pending report; its task must end then, not when the queue
// eventually runs the canceled block.
- (void)testCanceledReportEndsBackgroundTask {
  dispatch_queue_t queue = nil;
  __block int claims = 0;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue
                                                blackhole:YES
                                                claimHook:^(TeakSession* claiming) {
                                                  claims++;
                                                }];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([self openTaskCount], 1u);

  XCTAssertFalse([session resetReportDurationBlock]);
  XCTAssertEqual([self openTaskCount], 0u, @"canceling the report left its background task open");

  [self releaseReportQueue:queue];
  XCTAssertEqual(claims, 0, @"a canceled report was sent");
  XCTAssertEqual([self openTaskCount], 0u);
}

// Leaving the game twice schedules a second report while the first, canceled one still waits on the
// queue. When the first runs it must leave the second report's task open.
- (void)testCanceledReportLeavesTheNextReportsTaskOpen {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue blackhole:NO claimHook:nil];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  // Configured, not UserIdentified: this session has no user, and going Expiring again cancels the
  // first report the same way coming back does.
  XCTAssertTrue([session setState:[TeakSession Configured]]);
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([self openTaskCount], 1u, @"the first report's task was left open, or the second wasn't begun");

  [self releaseReportQueue:queue];

  XCTAssertEqual([self transmitCount], 1u, @"/session_stop was not sent exactly once");
  XCTAssertEqual([self openTaskCount], 1u, @"the canceled report ended the next report's task");

  TeakRequestSend* send = [self lastTransmit];
  [send.request response:nil payload:@{} withError:nil forSend:send];
  XCTAssertTrue([self waitUntil:^{ return (BOOL)([self openTaskCount] == 0); } timeout:5.0],
                @"the task was left open after /session_stop completed");
}

@end
