#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#import "TeakAppConfiguration.h"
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

@interface Teak (IdentifySupersedeTesting)
+ (dispatch_queue_t)operationQueue;
@end

@interface TeakSession (IdentifySupersedeTesting)
@property (strong, nonatomic, readwrite) TeakRemoteConfiguration* remoteConfiguration;
@property (strong, atomic) NSString* countryCode;
+ (TeakSession*)currentSession;
+ (void)logoutReusingCurrentSession:(BOOL)reuseSession;
- (BOOL)setState:(nonnull TeakState*)newState;
- (void)detachDeviceConfigurationObservers;
- (void)didExpire;
- (void)userProfileReceived:(nullable NSDictionary*)userProfile;
- (void)sendHeartbeat;
- (void)sendUserIdentifier;
+ (NSMutableArray*)whenUserIdIsReadyRunBlocks;
+ (NSMutableArray*)whenUserIdIsOrWasReadyRunInlineBlocks;
@end

// The heartbeat an identified session starts would ping the real server.
@interface TeakSession (IdentifySupersedeHeartbeat)
- (void)supersedeTest_sendHeartbeat;
@end

@implementation TeakSession (IdentifySupersedeHeartbeat)
- (void)supersedeTest_sendHeartbeat {
}
@end

// Only the latest identify is current. An older /users.json send, or the profile its reply
// replaced, must not land after the newer one.
@interface TeakIdentifySupersedeTests : XCTestCase
@property (strong, nonatomic) TeakRemoteConfiguration* configuredRemoteConfiguration;
@property (strong, nonatomic) NSDictionary* savedEndpointConfigurations;
@end

@implementation TeakIdentifySupersedeTests

+ (void)setUp {
  [super setUp];
  @try {
    [TeakConfiguration configureForAppId:@"test-app" andSecret:@"test-secret"];
  } @catch (NSException* exception) {
  }
}

+ (void)swapHeartbeat {
  method_exchangeImplementations(class_getInstanceMethod([TeakSession class], @selector(sendHeartbeat)),
                                 class_getInstanceMethod([TeakSession class], @selector(supersedeTest_sendHeartbeat)));
}

- (void)setUp {
  [super setUp];
  currentSession = nil;
  [TeakTransmitRecorder startRecording];
  @synchronized(currentSessionMutex) {
    [[TeakSession whenUserIdIsReadyRunBlocks] removeAllObjects];
    [[TeakSession whenUserIdIsOrWasReadyRunInlineBlocks] removeAllObjects];
  }
  [TeakIdentifySupersedeTests swapHeartbeat];
}

- (void)tearDown {
  [TeakTransmitRecorder stopRecording];
  dispatch_source_t heartbeat = [currentSession valueForKey:@"heartbeat"];
  if (heartbeat != nil) dispatch_source_cancel(heartbeat);
  [TeakIdentifySupersedeTests swapHeartbeat];
  if (self.configuredRemoteConfiguration != nil) {
    [self.configuredRemoteConfiguration setValue:self.savedEndpointConfigurations forKey:@"endpointConfigurations"];
  }
  [currentSession detachDeviceConfigurationObservers];
  if (currentSession != nil) [TeakEvent removeEventHandler:currentSession];
  currentSession = nil;
  [super tearDown];
}

#pragma mark - Helpers

- (void)drainOperationQueue {
  dispatch_sync([Teak operationQueue], ^{
                });
}

// Profile changes wait for something to send them; the batch timer never fires during a test.
- (void)configureEndpointsFor:(TeakSession*)session {
  if (self.configuredRemoteConfiguration == nil) {
    self.configuredRemoteConfiguration = session.remoteConfiguration;
    self.savedEndpointConfigurations = session.remoteConfiguration.endpointConfigurations;
  }
  NSString* usersPath = [NSString stringWithFormat:@"/games/%@/users.json", session.appConfiguration.appId];
  [session.remoteConfiguration setValue:@{kTeakHostname : @{
                                          @"/me/profile" : @{@"batch" : @{@"time" : @600}},
                                          // Long enough that a retry never fires during a test.
                                          usersPath : @{@"retry" : @{@"times" : @[ @60 ], @"jitter" : @0}}
                                        }}
                                 forKey:@"endpointConfigurations"];
}

// A failed reply to `identify`, so it waits to retry.
- (void)fail:(TeakRequestSend*)identify {
  [identify.request response:nil payload:@{} withError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil] forSend:identify];
  XCTAssertTrue(TeakTestWaitUntil(2.0, ^BOOL {
    return identify.retries == 1;
  }), @"the identify wasn't put on the ladder");
}

// Sends `session`'s /users.json for `userId` and returns that send.
- (TeakRequestSend*)identify:(TeakSession*)session as:(NSString*)userId {
  [self configureEndpointsFor:session];
  [session setState:[TeakSession Configured]];
  [session setValue:userId forKey:@"userId"];
  NSUInteger before = [TeakTransmitRecorder transmitCount];
  [session sendUserIdentifier];
  XCTAssertEqual([TeakTransmitRecorder transmitCount], before + 1, @"identify wasn't sent");
  return [TeakTransmitRecorder lastTransmit];
}

- (NSDictionary*)profileDictionary {
  return @{@"string_attributes" : @{@"level" : [NSNull null]}, @"number_attributes" : @{}, @"context" : @"test-context"};
}

#pragma mark - Identify

- (void)testNewIdentifyCancelsOneWaitingToRetry {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* first = [self identify:session as:@"player-a"];
  [self fail:first];

  TeakRequestSend* second = [self identify:session as:@"player-a"];

  XCTAssertTrue(first.cancelled, @"the older identify's retry can still land after the newer one");
  XCTAssertFalse(second.cancelled);
}

// An attempt in flight goes out ahead of the newer one and may count the launch, so it's left alone.
- (void)testNewIdentifyLeavesOneInFlight {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* first = [self identify:session as:@"player-a"];

  [self identify:session as:@"player-a"];

  XCTAssertFalse(first.cancelled, @"an identify in flight was cancelled");
}

// A superseded identify that was in flight gets no retry if it fails: its resend would land after
// the newer one.
- (void)testSupersededIdentifyIsNotRetriedWhenItFails {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* first = [self identify:session as:@"player-a"];
  [self identify:session as:@"player-a"];

  [first.request response:nil payload:@{} withError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil] forSend:first];

  XCTAssertFalse(TeakTestWaitUntil(0.5, ^BOOL {
    return first.retries > 0;
  }), @"the superseded identify went back on the ladder");
  XCTAssertNotEqual(session.currentState, [TeakSession UserIdentified], @"the superseded identify's failure was handled as a reply");
}

// A superseded identify that was in flight and gets a good reply still reaches the session.
- (void)testSupersededIdentifyStillHandlesAGoodReply {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* first = [self identify:session as:@"player-a"];
  [self identify:session as:@"player-a"];

  [first.request response:nil payload:@{@"country_code" : @"XX"} withError:nil forSend:first];

  XCTAssertTrue(TeakTestWaitUntil(2.0, ^BOOL {
    return [session.countryCode isEqualToString:@"XX"];
  }), @"the superseded identify's good reply was dropped");
}

// Logging out with no new identify yet still cancels it, and its reply doesn't reach the game.
- (void)testExpiringTheSessionCancelsItsIdentify {
  TeakSession* sessionA = [TeakSession currentSession];
  TeakRequestSend* identifyA = [self identify:sessionA as:@"player-a"];

  [TeakSession logoutReusingCurrentSession:YES];
  XCTAssertTrue(identifyA.cancelled, @"the expired session's identify was left to land");

  [identifyA.request response:nil payload:@{@"country_code" : @"XX"} withError:nil forSend:identifyA];
  XCTAssertFalse(TeakTestWaitUntil(0.5, ^BOOL {
    return sessionA.countryCode != nil;
  }), @"the cancelled identify's reply was handled");
}

// Another session's end-of-life cleanup leaves the current identify alone.
- (void)testExpiringAnotherSessionLeavesTheIdentify {
  TeakSession* sessionA = [TeakSession currentSession];
  [TeakSession logoutReusingCurrentSession:YES];
  TeakRequestSend* identifyB = [self identify:currentSession as:@"player-b"];

  [sessionA didExpire];

  XCTAssertFalse(identifyB.cancelled);
}

#pragma mark - Profile

- (TeakUserProfile*)profileWithPendingUpdateFor:(TeakSession*)session {
  [self configureEndpointsFor:session];
  [session userProfileReceived:[self profileDictionary]];
  TeakUserProfile* profile = session.userProfile;
  profile.batch.time = 600.0f;
  [profile setStringAttribute:@"5" forKey:@"level"];
  [self drainOperationQueue];
  return profile;
}

// The replaced profile's pending update goes out at once, and the new profile takes over its send.
- (void)testReplacedProfileSendsItsPendingUpdate {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* replaced = [self profileWithPendingUpdateFor:session];
  NSUInteger before = [TeakTransmitRecorder transmitCount];

  [session userProfileReceived:[self profileDictionary]];
  [self drainOperationQueue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], before + 1, @"the replaced profile's update was dropped");
  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];
  XCTAssertEqual(send.request, replaced);
  XCTAssertEqualObjects(send.payload[@"string_attributes"][@"level"], @"5");
  XCTAssertEqual(session.userProfile.currentSend, send, @"the new profile didn't take over the send");
}

// The new profile's first send cancels the handed-off one, so it can't land after with older values.
- (void)testNewProfilesSendCancelsTheHandedOffSend {
  TeakSession* session = [TeakSession currentSession];
  [self profileWithPendingUpdateFor:session];
  [session userProfileReceived:[self profileDictionary]];
  [self drainOperationQueue];
  TeakRequestSend* handedOff = [TeakTransmitRecorder lastTransmit];

  TeakUserProfile* replacement = session.userProfile;
  [replacement setStringAttribute:@"6" forKey:@"level"];
  [replacement send];
  [self drainOperationQueue];

  XCTAssertTrue(handedOff.cancelled, @"the old profile's send can still land after the new profile's");
  XCTAssertFalse([TeakTransmitRecorder lastTransmit].cancelled);
}

// A change made to the old profile after it was replaced goes nowhere.
- (void)testReplacedProfileIgnoresLaterChanges {
  TeakSession* session = [TeakSession currentSession];
  TeakUserProfile* replaced = [self profileWithPendingUpdateFor:session];
  [session userProfileReceived:[self profileDictionary]];
  [replaced setStringAttribute:@"7" forKey:@"level"];
  [self drainOperationQueue];
  NSUInteger before = [TeakTransmitRecorder transmitCount];

  [replaced send];
  [self drainOperationQueue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], before);
}

@end
