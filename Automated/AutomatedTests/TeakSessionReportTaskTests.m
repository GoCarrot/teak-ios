#import <XCTest/XCTest.h>

#import "TeakConfiguration.h"
#import "TeakEvent.h"
#import "TeakRequest+Internal.h"
#import "TeakSession.h"
#import "TeakSessionFixtures.h"
#import <Teak/Teak.h>

extern TeakSession* currentSession;

@interface Teak (ReportTaskTesting)
+ (dispatch_queue_t)sessionReportQueue;
+ (void)setSessionReportQueue:(dispatch_queue_t)queue;
@end

@interface TeakSession (ReportTaskTesting)
@property (strong, atomic) NSString* serverSessionId;
+ (TeakSession*)currentSession;
- (BOOL)setState:(nonnull TeakState*)newState;
- (void)detachDeviceConfigurationObservers;
- (BOOL)resetReportDurationBlock;
@end

static NSString* const SessionStopTaskName = @"io.teak.sdk.sessionStop";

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

- (void)setUp {
  [super setUp];
  currentSession = nil;
  [TeakTransmitRecorder startRecording];
  [TeakBackgroundTaskTracker startTrackingTasksNamed:SessionStopTaskName];
}

- (void)tearDown {
  [TeakBackgroundTaskTracker stopTracking];
  [TeakTransmitRecorder stopRecording];
  [Teak setSessionReportQueue:nil];
  [currentSession detachDeviceConfigurationObservers];
  if (currentSession != nil) [TeakEvent removeEventHandler:currentSession];
  currentSession = nil;
  [super tearDown];
}

#pragma mark - Helpers

// A session with a server id, so going Expiring schedules /session_stop. Its report runs on a
// suspended queue until -releaseReportQueue:.
- (TeakSession*)sessionWithHeldReportQueue:(dispatch_queue_t*)outQueue {
  dispatch_queue_t reportQueue = dispatch_queue_create("io.teak.test.reportTask", DISPATCH_QUEUE_SERIAL);
  dispatch_suspend(reportQueue);
  [Teak setSessionReportQueue:reportQueue];

  TeakSession* session = [TeakSession currentSession];
  session.serverSessionId = @"test-server-session";
  *outQueue = reportQueue;
  return session;
}

// Runs the held report, and everything queued behind it.
- (void)releaseReportQueue:(dispatch_queue_t)queue {
  dispatch_resume(queue);
  dispatch_sync(queue, ^{
                });
}

#pragma mark - Queue

// The global queues are singletons, so this is the default-QoS one and not the background or utility one.
- (void)testReportQueueIsDefaultQoS {
  [Teak setSessionReportQueue:nil];
  XCTAssertEqual([Teak sessionReportQueue], dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
}

#pragma mark - Task lifetime

// Handing the request to the network isn't the end of the report: the app can suspend with the
// request in flight. The task stays open until the request's reply comes back.
- (void)testTaskStaysOpenUntilTheStopRequestCompletes {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);

  [self releaseReportQueue:queue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u, @"/session_stop was not sent");
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"the task ended while /session_stop was still in flight");

  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];
  [send.request response:nil payload:@{} withError:nil forSend:send];
  XCTAssertTrue(TeakTestWaitUntil(5.0, ^{ return (BOOL)([TeakBackgroundTaskTracker openTaskCount] == 0); }),
                @"the task was left open after /session_stop completed");
}

// The server session id can be cleared while the report waits on its queue, leaving nothing to
// send. The task ends when the report runs.
- (void)testTaskEndsWhenTheServerSessionIdIsGoneByTheTimeTheReportRuns {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u);
  session.serverSessionId = nil;

  [self releaseReportQueue:queue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 0u, @"/session_stop was sent with no server session id");
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 0u, @"the task was left open with nothing to send");
}

// Returning to the game cancels the pending report; its task must end then, not when the queue
// eventually runs the canceled block.
- (void)testCanceledReportEndsBackgroundTask {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u);

  XCTAssertFalse([session resetReportDurationBlock]);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 0u, @"canceling the report left its background task open");

  [self releaseReportQueue:queue];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], 0u, @"a canceled report was sent");
}

// Leaving the game twice schedules a second report while the first, canceled one still waits on the
// queue. When the first runs it must leave the second report's task open.
- (void)testCanceledReportLeavesTheNextReportsTaskOpen {
  dispatch_queue_t queue = nil;
  TeakSession* session = [self sessionWithHeldReportQueue:&queue];
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  // Configured, not UserIdentified: this session has no user, and going Expiring again cancels the
  // first report the same way coming back does.
  XCTAssertTrue([session setState:[TeakSession Configured]]);
  XCTAssertTrue([session setState:[TeakSession Expiring]]);
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"the first report's task was left open, or the second wasn't begun");

  [self releaseReportQueue:queue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], 1u, @"/session_stop was not sent exactly once");
  XCTAssertEqual([TeakBackgroundTaskTracker openTaskCount], 1u, @"the canceled report ended the next report's task");
}

@end
