#import "TeakSessionFixtures.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "TeakAppConfiguration.h"
#import "TeakDeviceConfiguration.h"
#import "TeakRemoteConfiguration.h"
#import "TeakRequest+Internal.h"
#import "TeakSession.h"

@import OCMockito;

@implementation TeakSessionFixtures

+ (TeakSession*)mockSessionWithEndpointConfigurations:(NSDictionary*)endpointConfigurations {
  return [self mockSessionWithEndpointConfigurations:endpointConfigurations requestTimeoutInterval:60.0];
}

+ (TeakSession*)mockSessionWithEndpointConfigurations:(NSDictionary*)endpointConfigurations requestTimeoutInterval:(NSTimeInterval)requestTimeoutInterval {
  TeakAppConfiguration* appConfig = mock([TeakAppConfiguration class]);
  [given([appConfig appId]) willReturn:@"test-app-id"];
  [given([appConfig appVersion]) willReturn:@"1"];
  [given([appConfig appVersionName]) willReturn:@"1.0.0"];
  [given([appConfig bundleId]) willReturn:@"io.teak.test"];
  [given([appConfig isProduction]) willReturn:@NO];

  TeakDeviceConfiguration* deviceConfig = mock([TeakDeviceConfiguration class]);
  [given([deviceConfig platformString]) willReturn:@"iOS"];
  [given([deviceConfig deviceModel]) willReturn:@"iPhone-test"];
  [given([deviceConfig deviceId]) willReturn:@"test-device-id"];

  TeakRemoteConfiguration* remoteConfig = mock([TeakRemoteConfiguration class]);
  [given([remoteConfig endpointConfigurations]) willReturn:endpointConfigurations];
  [given([remoteConfig dynamicParameters]) willReturn:@{}];
  [given([remoteConfig requestTimeoutInterval]) willReturnDouble:requestTimeoutInterval];

  TeakSession* session = mock([TeakSession class]);
  [given([session appConfiguration]) willReturn:appConfig];
  [given([session deviceConfiguration]) willReturn:deviceConfig];
  [given([session remoteConfiguration]) willReturn:remoteConfig];
  [given([session sessionId]) willReturn:@"test-session"];
  [given([session userId]) willReturn:nil];
  return session;
}

@end

static NSString* trackedTaskName;
static NSMutableSet<NSNumber*>* openTrackedTasks;

@interface UIApplication (TeakBackgroundTaskTracker)
- (UIBackgroundTaskIdentifier)taskTracker_beginBackgroundTaskWithName:(NSString*)name expirationHandler:(void (^)(void))handler;
- (void)taskTracker_endBackgroundTask:(UIBackgroundTaskIdentifier)task;
@end

@implementation UIApplication (TeakBackgroundTaskTracker)
- (UIBackgroundTaskIdentifier)taskTracker_beginBackgroundTaskWithName:(NSString*)name expirationHandler:(void (^)(void))handler {
  // Swapped, so this calls the real method.
  UIBackgroundTaskIdentifier task = [self taskTracker_beginBackgroundTaskWithName:name expirationHandler:handler];
  if ([name isEqualToString:trackedTaskName] && task != UIBackgroundTaskInvalid) {
    @synchronized(openTrackedTasks) {
      [openTrackedTasks addObject:@(task)];
    }
  }
  return task;
}

- (void)taskTracker_endBackgroundTask:(UIBackgroundTaskIdentifier)task {
  @synchronized(openTrackedTasks) {
    [openTrackedTasks removeObject:@(task)];
  }
  [self taskTracker_endBackgroundTask:task];
}
@end

@implementation TeakBackgroundTaskTracker

+ (void)swapMethods {
  Class cls = [UIApplication class];
  method_exchangeImplementations(class_getInstanceMethod(cls, @selector(beginBackgroundTaskWithName:expirationHandler:)),
                                 class_getInstanceMethod(cls, @selector(taskTracker_beginBackgroundTaskWithName:expirationHandler:)));
  method_exchangeImplementations(class_getInstanceMethod(cls, @selector(endBackgroundTask:)),
                                 class_getInstanceMethod(cls, @selector(taskTracker_endBackgroundTask:)));
}

+ (void)startTrackingTasksNamed:(NSString*)name {
  trackedTaskName = [name copy];
  openTrackedTasks = [NSMutableSet set];
  [self swapMethods];
}

+ (void)stopTracking {
  NSSet<NSNumber*>* leftOpen;
  @synchronized(openTrackedTasks) {
    leftOpen = [openTrackedTasks copy];
  }
  for (NSNumber* task in leftOpen) {
    [[UIApplication sharedApplication] endBackgroundTask:task.unsignedIntegerValue];
  }
  [self swapMethods];
  trackedTaskName = nil;
}

+ (NSUInteger)openTaskCount {
  @synchronized(openTrackedTasks) {
    return openTrackedTasks.count;
  }
}

@end

static NSMutableArray<TeakRequestSend*>* recordedTransmits;
static BOOL recordedTransmitsReachNetwork;

@interface TeakRequest (TeakTransmitRecorder)
- (BOOL)transmitRecorder_transmitSend:(TeakRequestSend*)send;
@end

@implementation TeakRequest (TeakTransmitRecorder)
- (BOOL)transmitRecorder_transmitSend:(TeakRequestSend*)send {
  @synchronized(recordedTransmits) {
    [recordedTransmits addObject:send];
  }
  if (!recordedTransmitsReachNetwork) return NO;
  send.task = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:@"https://example.invalid"]];
  return YES;
}
@end

@implementation TeakTransmitRecorder

+ (void)swapMethods {
  Class cls = [TeakRequest class];
  method_exchangeImplementations(class_getInstanceMethod(cls, @selector(transmitSend:)),
                                 class_getInstanceMethod(cls, @selector(transmitRecorder_transmitSend:)));
}

+ (void)startRecording {
  recordedTransmits = [NSMutableArray array];
  recordedTransmitsReachNetwork = YES;
  [self swapMethods];
}

+ (void)stopRecording {
  [self swapMethods];
}

+ (void)setTransmitsReachNetwork:(BOOL)reachNetwork {
  recordedTransmitsReachNetwork = reachNetwork;
}

+ (NSUInteger)transmitCount {
  @synchronized(recordedTransmits) {
    return recordedTransmits.count;
  }
}

+ (NSArray<TeakRequestSend*>*)transmits {
  @synchronized(recordedTransmits) {
    return [recordedTransmits copy];
  }
}

+ (TeakRequestSend*)lastTransmit {
  @synchronized(recordedTransmits) {
    return recordedTransmits.lastObject;
  }
}

@end

BOOL TeakTestWaitUntil(NSTimeInterval timeout, BOOL (^condition)(void)) {
  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
  while ([deadline timeIntervalSinceNow] > 0) {
    @autoreleasepool {
      if (condition()) return YES;
      [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
  }
  return condition();
}
