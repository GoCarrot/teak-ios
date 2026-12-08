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

// Profile changes wait for something to send them, rather than a batch timer.
- (void)configureEndpointsFor:(TeakSession*)session {
  if (self.configuredRemoteConfiguration == nil) {
    self.configuredRemoteConfiguration = session.remoteConfiguration;
    self.savedEndpointConfigurations = session.remoteConfiguration.endpointConfigurations;
  }
  [session.remoteConfiguration setValue:@{kTeakHostname : @{@"/me/profile" : @{@"batch" : @{@"time" : @600}}}}
                                 forKey:@"endpointConfigurations"];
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

- (void)testNewIdentifyCancelsThePendingOne {
  TeakSession* session = [TeakSession currentSession];
  TeakRequestSend* first = [self identify:session as:@"player-a"];

  TeakRequestSend* second = [self identify:session as:@"player-a"];

  XCTAssertTrue(first.cancelled, @"the older identify was left to retry");
  XCTAssertFalse(second.cancelled);
}

// A user switch: A's identify is still out when B's starts on the replacement session.
- (void)testUserSwitchCancelsTheOldUsersIdentify {
  TeakSession* sessionA = [TeakSession currentSession];
  TeakRequestSend* identifyA = [self identify:sessionA as:@"player-a"];

  [TeakSession logoutReusingCurrentSession:YES];
  TeakRequestSend* identifyB = [self identify:currentSession as:@"player-b"];

  XCTAssertTrue(identifyA.cancelled, @"A's identify can still land after B's");
  XCTAssertFalse(identifyB.cancelled);
}

// Logging out with no new identify yet still cancels it, and its reply doesn't reach the game.
- (void)testExpiringTheSessionCancelsItsIdentify {
  TeakSession* sessionA = [TeakSession currentSession];
  TeakRequestSend* identifyA = [self identify:sessionA as:@"player-a"];

  [TeakSession logoutReusingCurrentSession:YES];
  XCTAssertTrue(identifyA.cancelled, @"the expired session's identify was left to retry");

  [identifyA.request response:nil payload:@{@"country_code" : @"XX"} withError:nil forSend:identifyA];
  [NSThread sleepForTimeInterval:0.3];
  XCTAssertNil(sessionA.countryCode, @"the cancelled identify's reply was handled");
}

// Another session expiring leaves the current identify alone.
- (void)testExpiringAnotherSessionLeavesTheIdentify {
  TeakSession* sessionA = [TeakSession currentSession];
  [TeakSession logoutReusingCurrentSession:YES];
  TeakRequestSend* identifyB = [self identify:currentSession as:@"player-b"];

  [sessionA setState:[TeakSession Expired]];

  XCTAssertFalse(identifyB.cancelled);
}

#pragma mark - Profile

// The replaced profile's update waiting for its batch timer doesn't go out when the timer fires.
- (void)testReplacedProfileDropsItsPendingUpdate {
  TeakSession* session = [TeakSession currentSession];
  [self configureEndpointsFor:session];
  [session userProfileReceived:[self profileDictionary]];
  TeakUserProfile* replaced = session.userProfile;
  replaced.batch.time = 600.0f;
  [replaced setStringAttribute:@"5" forKey:@"level"];
  [self drainOperationQueue];
  NSUInteger before = [TeakTransmitRecorder transmitCount];

  [session userProfileReceived:[self profileDictionary]];
  [self drainOperationQueue];
  // What the batch timer would do when it fires.
  [replaced send];
  [self drainOperationQueue];

  XCTAssertEqual([TeakTransmitRecorder transmitCount], before, @"the replaced profile's update went out");
}

- (void)testReplacedProfileCancelsItsSend {
  TeakSession* session = [TeakSession currentSession];
  [self configureEndpointsFor:session];
  [session userProfileReceived:[self profileDictionary]];
  TeakUserProfile* replaced = session.userProfile;
  [replaced setStringAttribute:@"5" forKey:@"level"];
  [replaced send];
  [self drainOperationQueue];
  TeakRequestSend* send = [TeakTransmitRecorder lastTransmit];
  XCTAssertEqual(send.request, replaced);

  [session userProfileReceived:[self profileDictionary]];
  [self drainOperationQueue];

  XCTAssertTrue(send.cancelled, @"the replaced profile's send can still land after the new profile's");
}

@end
