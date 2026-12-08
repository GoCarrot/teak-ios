#import <Foundation/Foundation.h>

@class TeakRequestSend;
@class TeakSession;

/// Builds the mocked session that tests of TeakRequest and its subclasses need: enough
/// app, device and remote configuration for a request to construct and sign its payload.
@interface TeakSessionFixtures : NSObject

/// A mocked session whose remote configuration returns `endpointConfigurations`
/// (hostname -> endpoint -> batch/retry settings), the same shape TeakRemoteConfiguration serves.
/// Pass @{} for a request that sends immediately, doesn't batch and retries on the default ladder.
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

/// Records each send TeakRequest hands to -transmitSend: instead of hitting the network. Like the
/// real one it gives the send a task once it's handed to the network, unless a test says the
/// transmit fails first. Start it in setUp and stop it in tearDown.
@interface TeakTransmitRecorder : NSObject

/// Starts recording, with transmits reaching the network.
+ (void)startRecording;

+ (void)stopRecording;

/// Whether later transmits reach the network. NO makes -transmitSend: return NO.
+ (void)setTransmitsReachNetwork:(BOOL)reachNetwork;

+ (NSUInteger)transmitCount;

+ (nullable TeakRequestSend*)lastTransmit;

/// Every send transmitted since recording started, in order. A resend appears again.
+ (nonnull NSArray<TeakRequestSend*>*)transmits;

@end

/// Runs the current run loop until `condition` is true or `timeout` passes. Returns the last result.
BOOL TeakTestWaitUntil(NSTimeInterval timeout, BOOL (^_Nonnull condition)(void));
