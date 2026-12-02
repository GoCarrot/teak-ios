#import "TeakUserProfile.h"
#import "Teak+Internal.h"
#import "TeakSession.h"
#import "TeakHelpers.h"

@interface TeakUserProfile ()
@property (strong, nonatomic) NSMutableDictionary* stringAttributes;
@property (strong, nonatomic) NSMutableDictionary* numberAttributes;
@property (strong, nonatomic) NSString* context;
@property (strong, nonatomic) dispatch_block_t scheduledBlock;
@property (strong, nonatomic) NSDate* firstSetTime;
// Lets the server tell which of two overlapping sends is newer: 1 for the first payload, +1 for each
// after. A retry resends the frozen send, so it keeps its number. Only touched on operationQueue.
@property (nonatomic) NSUInteger profileSeq;
@end

// Begins a background task and returns the block that ends it. The block ends the task at most
// once however often it's called, and iOS expiring the task calls it too.
static dispatch_block_t TeakBeginBackgroundTask(NSString* name) {
  NSObject* lock = [[NSObject alloc] init];
  __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
  __block BOOL ended = NO;
  dispatch_block_t end = ^{
    UIBackgroundTaskIdentifier toEnd = UIBackgroundTaskInvalid;
    @synchronized(lock) {
      if (!ended) {
        ended = YES;
        toEnd = task;
      }
    }
    if (toEnd != UIBackgroundTaskInvalid) {
      [[UIApplication sharedApplication] endBackgroundTask:toEnd];
    }
  };
  UIBackgroundTaskIdentifier begun = [[UIApplication sharedApplication] beginBackgroundTaskWithName:name expirationHandler:end];
  BOOL endedBeforeStored;
  @synchronized(lock) {
    task = begun;
    endedBeforeStored = ended;
  }
  // An end that ran before the id was stored had nothing to end, so end it here.
  if (endedBeforeStored && begun != UIBackgroundTaskInvalid) {
    [[UIApplication sharedApplication] endBackgroundTask:begun];
  }
  return end;
}

@implementation TeakUserProfile

- (TeakUserProfile*)initForSession:(TeakSession*)session withDictionary:(NSDictionary*)dictionary {
  self = [super initWithSession:session forHostname:kTeakHostname withEndpoint:@"/me/profile" withPayload:@{} method:TeakRequest_POST callback:nil addCommonPayload:YES];
  if (self) {
    self.stringAttributes = [dictionary[@"string_attributes"] mutableCopy];
    self.numberAttributes = [dictionary[@"number_attributes"] mutableCopy];
    self.context = [dictionary[@"context"] copy];
  }
  return self;
}

- (void)setNumericAttribute:(double)value forKey:(NSString*)key {
  [self setAttribute:[NSNumber numberWithDouble:value] forKey:key inDictionary:self.numberAttributes];
}

- (void)setStringAttribute:(NSString*)value forKey:(NSString*)key {
  [self setAttribute:value forKey:key inDictionary:self.stringAttributes];
}

- (void)setAttribute:(id)value forKey:(NSString*)key inDictionary:(NSMutableDictionary*)dictionary {
  // The nil-guard, firstSetTime stamp, equality test, and write all run on the serial
  // operationQueue so the dictionary is only ever touched from one queue. Reading the
  // dict on the caller's queue while the writer mutates it here is a use-after-free.
  dispatch_async([Teak operationQueue], ^{
    // Future-Pat: *only* check vs nil here, not NSNull. NSNull is fine.
    if (dictionary[key] == nil) {
      return;
    }

    if (self.firstSetTime == nil) {
      self.firstSetTime = [NSDate date];
    }

    BOOL safeNotEquals = dictionary[key] == [NSNull null] || ![dictionary[key] isEqual:value];

    if (safeNotEquals) {
      if (self.scheduledBlock != nil) {
        dispatch_block_cancel(self.scheduledBlock);
      }

      dictionary[key] = value;

      self.scheduledBlock = dispatch_block_create(DISPATCH_BLOCK_INHERIT_QOS_CLASS, ^{
        [self send];
      });

      dispatch_time_t delayTime = dispatch_time(DISPATCH_TIME_NOW, self.batch.time * NSEC_PER_SEC);
      dispatch_after(delayTime, [Teak operationQueue], self.scheduledBlock);

      // A change made once the session is ending can't count on the app staying awake for the batch
      // timer, so send it now. The send goes to the back of operationQueue, so changes already
      // waiting there go out with it.
      TeakState* sessionState = self.session.currentState;
      if (sessionState == [TeakSession Expiring] || sessionState == [TeakSession Expired]) {
        [self sendHoldingBackgroundTask];
      }
    }
  });
}

// The app can suspend while the send waits on operationQueue or is in flight. Whether an update is
// pending can only be read on operationQueue, so the task is begun either way and ends there when
// there's nothing to send.
- (void)sendHoldingBackgroundTask {
  [self sendWithCompletion:TeakBeginBackgroundTask(@"io.teak.sdk.profileFlush")];
}

// Starts a send only when an attribute change is pending. The send happens on the operation queue,
// so this always returns YES. `completion` runs once the send carrying the update is done. With no
// update pending it waits on the send still in flight or waiting to retry, which carries the last
// update, or runs right away if there's none.
- (BOOL)sendWithCompletion:(dispatch_block_t)completion {
  // Hop onto the serial operationQueue that setAttribute:forKey:inDictionary: mutates the
  // attribute dictionaries on, so these reads are never concurrent with those writes.
  dispatch_async([Teak operationQueue], ^{
    // No scheduledBlock means no pending update
    if (self.scheduledBlock != nil) {
      dispatch_block_cancel(self.scheduledBlock);
      self.scheduledBlock = nil;

      NSMutableDictionary* payload = [self.payload mutableCopy];
      [payload addEntriesFromDictionary:@{
        @"string_attributes" : [self.stringAttributes copy],
        @"number_attributes" : [self.numberAttributes copy],
        @"context" : [self.context copy],
        @"profile_seq" : @(++self.profileSeq),
        @"ms_since_first_event" : [NSNumber numberWithDouble:[self.firstSetTime timeIntervalSinceNow] * -1000.0]
      }];
      self.payload = payload;

      // Every send carries the full attribute dictionaries, not just what changed, so this send
      // covers everything the last one did. Cancel the last one rather than let its retries or
      // its attempt in flight land after this one with older values. Whatever was waiting on the
      // last one now waits on this one.
      TeakRequestSend* lastSend = self.currentSend;
      dispatch_block_t waiting = [lastSend takeCompletion];
      [lastSend cancel];
      dispatch_block_t both = completion;
      if (waiting != nil) {
        both = completion == nil ? waiting : ^{
          waiting();
          completion();
        };
      }
      [super sendWithCompletion:both];

      self.firstSetTime = nil;
    } else {
      TeakRequestSend* lastSend = self.currentSend;
      if (lastSend != nil) {
        [lastSend addCompletion:completion];
      } else if (completion != nil) {
        completion();
      }
    }
  });
  return YES;
}

@end
