#import "TeakEvent.h"
#import "TeakState.h"
#import "TeakUserProfile.h"
#import <UIKit/UIKit.h>

@class TeakSession;
@class TeakNotification;
@class TeakAppConfiguration;
@class TeakDeviceConfiguration;
@class TeakRemoteConfiguration;
@class TeakLaunchDataOperation;
@class TeakChannelStatus;

extern NSString* _Nonnull const TeakOptedIn;
extern NSString* _Nonnull const TeakOptedOut;
extern NSString* _Nonnull const TeakAvailable;

typedef void (^UserIdReadyBlock)(TeakSession* _Nonnull);

// Begins a background task and returns the block that ends it, safe to call more than once.
extern dispatch_block_t _Nonnull TeakBeginBackgroundTask(NSString* _Nonnull name);

@interface TeakSession : NSObject <TeakEventHandler>
@property (strong, nonatomic, readonly) TeakAppConfiguration* _Nonnull appConfiguration;
@property (strong, nonatomic, readonly) TeakDeviceConfiguration* _Nonnull deviceConfiguration;
@property (strong, nonatomic, readonly) TeakRemoteConfiguration* _Nonnull remoteConfiguration;
@property (strong, nonatomic, readonly) NSString* _Nullable userId;
@property (strong, nonatomic, readwrite) NSString* _Nullable email;
@property (strong, nonatomic, readonly) NSString* _Nullable facebookId;
@property (strong, nonatomic, readonly) NSString* _Nonnull sessionId;
@property (strong, atomic, readonly) TeakState* _Nonnull currentState;
@property (strong, atomic, readonly) TeakUserProfile* _Nonnull userProfile;
@property (strong, atomic, readonly) TeakChannelStatus* _Nonnull emailStatus;
@property (strong, atomic, readonly) TeakChannelStatus* _Nonnull pushStatus;
@property (strong, atomic, readonly) TeakChannelStatus* _Nonnull smsStatus;
@property (strong, atomic, readonly) NSDictionary* _Nullable additionalData;

DeclareTeakState(Created);
DeclareTeakState(Configured);
DeclareTeakState(IdentifyingUser);
DeclareTeakState(UserIdentified);
DeclareTeakState(Expiring);
DeclareTeakState(Expired);

+ (nullable TeakSession*)currentSessionOrNil;

+ (void)registerStaticEventListeners;

+ (void)whenUserIdIsReadyRun:(nonnull UserIdReadyBlock)block;
+ (void)whenUserIdIsOrWasReadyRun:(nonnull UserIdReadyBlock)block;
// Like +whenUserIdIsOrWasReadyRun:, but runs the block under currentSessionMutex instead of on a
// global queue: on the calling thread, before returning, when it doesn't have to wait. Work the block
// queues is therefore queued ahead of anything the caller does next. Blocks run in the order they
// were added. A block must only hand its work to another queue. A block also waits until the session
// has a user profile, and is dropped if its user is logged out first.
+ (void)whenUserIdIsOrWasReadyRunInline:(nonnull UserIdReadyBlock)block;

+ (void)didLaunchWithData:(nonnull TeakLaunchDataOperation*)launchData;
@end
