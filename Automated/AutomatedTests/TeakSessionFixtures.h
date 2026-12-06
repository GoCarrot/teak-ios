#import <Foundation/Foundation.h>

@class TeakSession;

/// Builds the mocked session that tests of TeakRequest and its subclasses need: enough
/// app, device and remote configuration for a request to construct and sign its payload.
@interface TeakSessionFixtures : NSObject

/// A mocked session whose remote configuration returns `endpointConfigurations`
/// (hostname -> endpoint -> batch/retry settings), the same shape TeakRemoteConfiguration serves.
/// Pass @{} for a request that sends immediately, doesn't batch and doesn't retry on a schedule.
+ (nonnull TeakSession*)mockSessionWithEndpointConfigurations:(nonnull NSDictionary*)endpointConfigurations;

/// As above, with the remote configuration's request timeout (seconds) set.
+ (nonnull TeakSession*)mockSessionWithEndpointConfigurations:(nonnull NSDictionary*)endpointConfigurations requestTimeoutInterval:(NSTimeInterval)requestTimeoutInterval;

@end

/// Tracks which background tasks with one name are open, by swapping in UIApplication begin/end
/// methods that call through to the real ones. Start it in setUp and stop it in tearDown.
@interface TeakBackgroundTaskTracker : NSObject

/// Starts tracking tasks begun with `name`.
+ (void)startTrackingTasksNamed:(nonnull NSString*)name;

/// Ends any tracked task a test left open, then stops tracking.
+ (void)stopTracking;

/// How many tracked tasks are open now.
+ (NSUInteger)openTaskCount;

@end

/// Runs the current run loop until `condition` is true or `timeout` passes. Returns the last result.
BOOL TeakTestWaitUntil(NSTimeInterval timeout, BOOL (^_Nonnull condition)(void));
