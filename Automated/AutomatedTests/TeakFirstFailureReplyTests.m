#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#import "TeakAppConfiguration.h"
#import "TeakConfiguration.h"
#import "TeakEvent.h"
#import "TeakHelpers.h"
#import "TeakLaunchData.h"
#import "TeakNotification.h"
#import "TeakRemoteConfiguration.h"
#import "TeakRequest+Internal.h"
#import "TeakSession.h"
#import "TeakSessionFixtures.h"
#import "TeakUserProfile.h"
#import "TeakWaitForDeepLink.h"
#import <Teak/Teak.h>

extern TeakSession* currentSession;
extern NSString* const currentSessionMutex;
extern Teak* _teakSharedInstance;

@interface Teak (FirstFailureTesting)
@property (strong, nonatomic) NSOperationQueue* operationQueue;
@property (strong, nonatomic) TeakWaitForDeepLink* waitForDeepLink;
@end

@interface TeakRemoteConfiguration (FirstFailureTesting)
- (void)configureForSession:(nonnull TeakSession*)session;
@end

@interface TeakSession (FirstFailureTesting)
@property (strong, atomic) TeakLaunchDataOperation* launchDataOperation;
+ (TeakSession*)currentSession;
+ (void)setUserId:(nonnull NSString*)userId andEmail:(nullable NSString*)email andFacebookId:(nullable NSString*)facebookId;
- (BOOL)setState:(nonnull TeakState*)newState;
- (void)detachDeviceConfigurationObservers;
- (void)userProfileReceived:(nullable NSDictionary*)userProfile;
- (void)sendHeartbeat;
- (void)sendUserIdentifier;
+ (NSMutableArray*)whenUserIdIsReadyRunBlocks;
+ (NSMutableArray*)whenUserIdIsOrWasReadyRunInlineBlocks;
@end

@interface TeakUserProfile (FirstFailureTesting)
@property (strong, nonatomic) NSMutableDictionary* stringAttributes;
@end

// The heartbeat an identified session starts would ping the real server.
@interface TeakSession (FirstFailureHeartbeat)
- (void)firstFailureTest_sendHeartbeat;
@end

@implementation TeakSession (FirstFailureHeartbeat)
- (void)firstFailureTest_sendHeartbeat {
}
@end

// The launch waits on settings.json and then /users.json, so their callbacks can't wait out the
// retry ladder: they hear the first failure while the retries carry on, and hear again only if a
// retry gets an answer. Every ladder here has no delay, so no retry outlives its test.
@interface TeakFirstFailureReplyTests : XCTestCase
@property (strong, nonatomic) Teak* savedSharedInstance;
@property (strong, nonatomic) NSMutableArray<NSDictionary*>* replies;
@end

@implementation TeakFirstFailureReplyTests

+ (void)setUp {
  [super setUp];
  @try {
    [TeakConfiguration configureForAppId:@"test-app" andSecret:@"test-secret"];
  } @catch (NSException* exception) {
  }
}

+ (void)swapHeartbeat {
  method_exchangeImplementations(class_getInstanceMethod([TeakSession class], @selector(sendHeartbeat)),
                                 class_getInstanceMethod([TeakSession class], @selector(firstFailureTest_sendHeartbeat)));
}

- (void)setUp {
  [super setUp];
  self.savedSharedInstance = _teakSharedInstance;
  self.replies = [NSMutableArray array];
  currentSession = nil;
  [TeakTransmitRecorder startRecording];
  // Blocks other tests left waiting would run against this test's session.
  @synchronized(currentSessionMutex) {
    [[TeakSession whenUserIdIsReadyRunBlocks] removeAllObjects];
    [[TeakSession whenUserIdIsOrWasReadyRunInlineBlocks] removeAllObjects];
  }
  [TeakFirstFailureReplyTests swapHeartbeat];
}

- (void)tearDown {
  // Let a scheduled retry reach the recorder rather than the network.
  [self spin];
  [TeakTransmitRecorder stopRecording];
  dispatch_source_t heartbeat = [currentSession valueForKey:@"heartbeat"];
  if (heartbeat != nil) dispatch_source_cancel(heartbeat);
  [TeakFirstFailureReplyTests swapHeartbeat];
  [currentSession detachDeviceConfigurationObservers];
  if (currentSession != nil) [TeakEvent removeEventHandler:currentSession];
  currentSession = nil;
  _teakSharedInstance = self.savedSharedInstance;
  [super tearDown];
}

#pragma mark - Helpers

- (void)spin {
  [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
}

- (void)installOperationQueue {
  _teakSharedInstance = [[Teak alloc] init];
  _teakSharedInstance.operationQueue = [[NSOperationQueue alloc] init];
  _teakSharedInstance.waitForDeepLink = [[TeakWaitForDeepLink alloc] init];
  [_teakSharedInstance.waitForDeepLink addToQueue:_teakSharedInstance.operationQueue];
}

// A /users.json answer whose profile has this "level".
- (NSDictionary*)profileReplyWithLevel:(id)level {
  return @{@"user_profile" : @{@"string_attributes" : @{@"level" : level}, @"number_attributes" : @{}, @"context" : @"test-context"}};
}

- (BOOL)waitForTransmits:(NSUInteger)count {
  return TeakTestWaitUntil(5.0, ^BOOL {
    return [TeakTransmitRecorder transmitCount] >= count;
  });
}

- (BOOL)waitForReplies:(NSUInteger)count {
  return TeakTestWaitUntil(5.0, ^BOOL {
    @synchronized(self.replies) {
      return self.replies.count >= count;
    }
  });
}

- (TeakRequestResponse)recordReply {
  NSMutableArray<NSDictionary*>* replies = self.replies;
  return ^(NSDictionary* reply) {
    @synchronized(replies) {
      [replies addObject:reply];
    }
  };
}

- (NSDictionary*)configurationFor:(NSString*)endpoint ladder:(NSArray*)times {
  return @{kTeakHostname : @{endpoint : @{@"retry" : @{@"times" : times, @"jitter" : @0}}}};
}

- (TeakRequest*)requestWithLadder:(NSArray*)times callback:(TeakRequestResponse)callback {
  TeakSession* session = [TeakSessionFixtures mockSessionWithEndpointConfigurations:[self configurationFor:@"/me/other" ladder:times]];
  TeakRequest* request = [TeakRequest requestWithSession:session
                                             forEndpoint:@"/me/other"
                                             withPayload:@{}
                                                  method:TeakRequest_POST
                                                callback:callback];
  request.repliesOnFirstFailure = YES;
  return request;
}

// Hands a reply to a send the way the URL delegate does. Status 0 is no reply at all.
- (void)reply:(TeakRequestSend*)send status:(NSInteger)status payload:(NSDictionary*)payload {
  NSHTTPURLResponse* response = status == 0 ? nil : [[NSHTTPURLResponse alloc] initWithURL:send.urlRequest.URL statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:@{}];
  NSError* error = status == 0 ? [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil] : nil;
  [send.request response:response payload:payload withError:error forSend:send];
}

- (void)fail:(TeakRequestSend*)send {
  [self reply:send status:0 payload:@{}];
}

#pragma mark - The request

- (void)testFirstFailureReachesTheCallbackBeforeTheRetryGoesOut {
  NSMutableArray<NSNumber*>* transmitsSeen = [NSMutableArray array];
  TeakRequest* request = [self requestWithLadder:@[ @0 ]
                                        callback:^(NSDictionary* reply) {
                                          // Long enough for a retry scheduled ahead of this to go out.
                                          [NSThread sleepForTimeInterval:0.2];
                                          @synchronized(transmitsSeen) {
                                            [transmitsSeen addObject:@([TeakTransmitRecorder transmitCount])];
                                          }
                                        }];
  [request send];
  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];

  [self fail:send];

  XCTAssertTrue([self waitForTransmits:2], @"the retry didn't go out");
  XCTAssertEqual([TeakTransmitRecorder lastTransmit], send, @"the retry wasn't the same send");
  @synchronized(transmitsSeen) {
    XCTAssertEqualObjects(transmitsSeen, @[ @1 ]);
  }
}

- (void)testARetryThatGetsAnAnswerReachesTheCallbackToo {
  [[self requestWithLadder:@[ @0 ] callback:[self recordReply]] send];
  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];

  [self reply:send status:503 payload:@{}];
  XCTAssertTrue([self waitForTransmits:2]);
  [self reply:send status:200 payload:@{@"answer" : @1}];

  XCTAssertTrue([self waitForReplies:2], @"the answer never reached the callback");
  XCTAssertEqualObjects(self.replies, (@[ @{}, @{@"answer" : @1} ]));
}

- (void)testALadderThatRunsOutDoesNotRepeatTheFailure {
  __block BOOL done = NO;
  TeakRequest* request = [self requestWithLadder:@[ @0, @0 ] callback:[self recordReply]];
  [request sendWithCompletionHandler:^{
    done = YES;
  }];
  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];

  for (NSUInteger attempt = 1; attempt <= 3; attempt++) {
    XCTAssertTrue([self waitForTransmits:attempt]);
    [self fail:send];
  }

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return done;
  }));
  XCTAssertEqual(self.replies.count, 1u);
}

- (void)testACancelledRetryDoesNotRepeatTheFailure {
  [[self requestWithLadder:@[ @0 ] callback:[self recordReply]] send];
  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];
  [self fail:send];
  XCTAssertTrue([self waitForTransmits:2]);

  [send cancel];
  [send.request response:nil payload:@{} withError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil] forSend:send];
  [self spin];

  XCTAssertEqual(self.replies.count, 1u);
}

- (void)testWithRetriesOffTheOnlyFailureStillReachesTheCallback {
  [[self requestWithLadder:@[] callback:[self recordReply]] send];

  [self fail:[TeakTransmitRecorder lastTransmit]];

  XCTAssertTrue([self waitForReplies:1]);
}

- (void)testAnyOtherRequestHearsNothingUntilItsLastReply {
  TeakRequest* request = [self requestWithLadder:@[ @0 ] callback:[self recordReply]];
  request.repliesOnFirstFailure = NO;
  [request send];
  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];

  [self fail:send];
  XCTAssertTrue([self waitForTransmits:2]);
  XCTAssertEqual(self.replies.count, 0u);

  [self fail:send];
  XCTAssertTrue([self waitForReplies:1]);
}

- (void)testACallbackThatRaisesDoesNotLoseTheRetry {
  [[self requestWithLadder:@[ @0 ]
                  callback:^(NSDictionary* reply) {
                    [NSException raise:NSInternalInconsistencyException format:@"callback"];
                  }] send];

  [self fail:[TeakTransmitRecorder lastTransmit]];

  XCTAssertTrue([self waitForTransmits:2], @"the retry didn't go out");
}

#pragma mark - The launch requests

- (void)testSettingsRequestReportsItsFirstFailure {
  [self installOperationQueue];
  TeakSession* session = [TeakSessionFixtures mockSessionWithEndpointConfigurations:[self configurationFor:@"/games/test-app-id/settings.json" ladder:@[ @0 ]]];
  TeakRemoteConfiguration* remoteConfiguration = [[TeakRemoteConfiguration alloc] init];
  [remoteConfiguration configureForSession:session];
  XCTAssertTrue([self waitForTransmits:1]);

  [self fail:[TeakTransmitRecorder lastTransmit]];

  // The hostname is what moves the session on to identify.
  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return remoteConfiguration.hostname != nil;
  }));
  XCTAssertTrue([self waitForTransmits:2], @"the retry didn't go out");
}

// A session that has just sent /users.json.
- (TeakRequestSend*)identifyInFlightFor:(TeakSession*)session {
  NSString* endpoint = [NSString stringWithFormat:@"/games/%@/users.json", session.appConfiguration.appId];
  [session.remoteConfiguration setValue:[self configurationFor:endpoint ladder:@[ @0 ]] forKey:@"endpointConfigurations"];
  XCTAssertTrue([session setState:[TeakSession Configured]]);
  if (session.userId == nil) [session setValue:@"test-player" forKey:@"userId"];
  [session sendUserIdentifier];
  return [TeakTransmitRecorder lastTransmit];
}

- (void)testIdentifyDeliversTheLaunchAfterItsFirstFailure {
  TeakSession* session = [TeakSession currentSession];
  TeakLaunchDataOperation* launchData = [TeakLaunchDataOperation unattributed];
  [launchData start];
  session.launchDataOperation = launchData;
  __block NSUInteger summaries = 0;
  id observer = [[NSNotificationCenter defaultCenter] addObserverForName:TeakPostLaunchSummary
                                                                  object:session
                                                                   queue:nil
                                                              usingBlock:^(NSNotification* notification) {
                                                                summaries++;
                                                              }];
  TeakRequestSend* identify = [self identifyInFlightFor:session];

  [self fail:identify];

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return summaries == 1;
  }), @"no post-launch summary after the first failure");
  XCTAssertEqual(session.currentState, [TeakSession UserIdentified]);
  XCTAssertTrue([self waitForTransmits:2], @"the retry didn't go out");

  [self reply:identify status:200 payload:[self profileReplyWithLevel:@"5"]];

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return [session.userProfile.stringAttributes[@"level"] isEqual:@"5"];
  }), @"the retry's profile was never applied");
  [self spin];
  XCTAssertEqual(summaries, 1u);
  [[NSNotificationCenter defaultCenter] removeObserver:observer];
}

// Dispatches `launchData`, fails its identify, then answers the retry with `lateLink`.
// Returns the routes followed, by name, in order.
- (NSArray<NSString*>*)routesForLaunch:(TeakLaunchDataOperation*)launchData thenLateLink:(NSString*)lateLink {
  NSMutableArray<NSString*>* routed = [NSMutableArray array];
  [TeakLink registerRoute:@"/first-failure/:name"
                     name:@""
              description:@""
                    block:^(NSDictionary* parameters) {
                      @synchronized(routed) {
                        [routed addObject:parameters[@"name"]];
                      }
                    }];
  TeakSession* session = [TeakSession currentSession];
  [launchData start];
  session.launchDataOperation = launchData;
  TeakRequestSend* identify = [self identifyInFlightFor:session];
  // Routing needs a queue to run on. Set only now, so entering Configured above queued no identify.
  [self spin];
  [self installOperationQueue];

  [self fail:identify];
  XCTAssertTrue([self waitForTransmits:2]);
  [self reply:identify status:200 payload:@{@"deep_link" : lateLink}];
  [self spin];
  [_teakSharedInstance.operationQueue waitUntilAllOperationsAreFinished];

  @synchronized(routed) {
    return [routed copy];
  }
}

- (NSString*)linkTo:(NSString*)name {
  return [NSString stringWithFormat:@"teak%@:///first-failure/%@", [TeakConfiguration configuration].appConfiguration.appId, name];
}

- (void)testALateDeepLinkIsFollowedWhenTheLaunchHadNone {
  NSString* lateLink = [[self linkTo:@"late"] stringByAppendingString:@"?teak_rewardlink_id=1&teak_reward_id=9"];

  NSArray<NSString*>* routed = [self routesForLaunch:[TeakLaunchDataOperation unattributed] thenLateLink:lateLink];

  XCTAssertEqualObjects(routed, @[ @"late" ]);
  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return [[TeakTransmitRecorder lastTransmit].request.endpoint isEqualToString:@"/9/clicks"];
  }), @"the late link's reward wasn't claimed");
}

- (void)testALateDeepLinkIsIgnoredWhenTheLaunchAlreadyFollowedOne {
  TeakLaunchDataOperation* launch = [TeakLaunchDataOperation fromOpenUrl:[NSURL URLWithString:[self linkTo:@"first"]]];

  NSArray<NSString*>* routed = [self routesForLaunch:launch thenLateLink:[self linkTo:@"late"]];

  XCTAssertEqualObjects(routed, @[ @"first" ]);
}

- (void)testALateDeepLinkDoesNotClaimTheLaunchRewardAgain {
  TeakNotification* notification = [[TeakNotification alloc] initWithDictionary:@{@"teakNotifId" : @"1", @"teakRewardIdStr" : @"8"}];
  NSString* lateLink = [[self linkTo:@"late"] stringByAppendingString:@"?teak_reward_id=9"];

  NSArray<NSString*>* routed = [self routesForLaunch:[TeakLaunchDataOperation fromPushNotification:notification] thenLateLink:lateLink];

  XCTAssertEqualObjects(routed, @[ @"late" ]);
  NSArray<NSString*>* endpoints = [[TeakTransmitRecorder transmits] valueForKeyPath:@"request.endpoint"];
  XCTAssertEqualObjects([endpoints filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH '/clicks'"]], @[ @"/8/clicks" ]);
}

- (void)testAPropertySetWhileIdentifyIsRetryingIsKept {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* identify = [self identifyInFlightFor:session];
  [self fail:identify];
  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return session.currentState == [TeakSession UserIdentified];
  }));
  XCTAssertTrue([self waitForTransmits:2]);

  [[[Teak alloc] init] setStringAttribute:@"5" forKey:@"level"];
  [self reply:identify status:200 payload:[self profileReplyWithLevel:[NSNull null]]];

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return [session.userProfile.stringAttributes[@"level"] isEqual:@"5"];
  }), @"the property was dropped");
}

- (void)testAPropertySetAfterIdentifyGivesUpIsKeptForTheNextIdentify {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* identify = [self identifyInFlightFor:session];
  [self fail:identify];
  XCTAssertTrue([self waitForTransmits:2]);
  [self fail:identify];
  [self spin];

  [[[Teak alloc] init] setStringAttribute:@"5" forKey:@"level"];
  [session sendUserIdentifier];
  [self reply:[TeakTransmitRecorder lastTransmit] status:200 payload:[self profileReplyWithLevel:[NSNull null]]];

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return [session.userProfile.stringAttributes[@"level"] isEqual:@"5"];
  }), @"the property was dropped");
}

- (void)testAPropertyWaitingForOnePlayersProfileDoesNotReachTheNext {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* identify = [self identifyInFlightFor:session];
  [self fail:identify];
  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return session.currentState == [TeakSession UserIdentified];
  }));
  [[[Teak alloc] init] setStringAttribute:@"5" forKey:@"level"];

  [TeakSession setUserId:@"other-player" andEmail:nil andFacebookId:nil];
  TeakSession* next = [TeakSession currentSession];
  XCTAssertNotEqual(next, session);
  [self reply:[self identifyInFlightFor:next] status:200 payload:[self profileReplyWithLevel:[NSNull null]]];

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return next.currentState == [TeakSession UserIdentified];
  }));
  [self spin];
  XCTAssertEqualObjects(next.userProfile.stringAttributes[@"level"], [NSNull null]);
}

- (void)testAFailedIdentifyKeepsTheProfileAlreadyLoaded {
  TeakSession* session = [TeakSession currentSession];
  [session userProfileReceived:@{@"string_attributes" : @{@"level" : @"4"}, @"number_attributes" : @{}, @"context" : @"test-context"}];
  TeakUserProfile* loaded = session.userProfile;
  TeakRequestSend* identify = [self identifyInFlightFor:session];

  [self fail:identify];

  XCTAssertTrue(TeakTestWaitUntil(5.0, ^BOOL {
    return session.currentState == [TeakSession UserIdentified];
  }));
  XCTAssertEqual(session.userProfile, loaded);
}

@end
