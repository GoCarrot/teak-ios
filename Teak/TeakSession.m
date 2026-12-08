#import "TeakSession.h"
#import "AdditionalDataEvent.h"
#import "FacebookAccessTokenEvent.h"
#import "Teak+Internal.h"
#import "TeakAppConfiguration.h"
#import "TeakDebugConfiguration.h"
#import "TeakDeviceConfiguration.h"
#import "TeakLaunchData.h"
#import "TeakLiveActivityTokenCache.h"
#import "TeakRemoteConfiguration.h"
#import "TeakRequest+Internal.h"
#import "TeakRequest.h"
#import "TeakReward.h"
#import "TeakUserProfile.h"
#import "UserDataEvent.h"
#import "UserIdEvent.h"
#import "TeakHelpers.h"
#import "TeakKVOHelpers.h"

#import <stdatomic.h>

NSTimeInterval TeakSameSessionDeltaSeconds = 120.0;

TeakSession* currentSession;
NSString* const currentSessionMutex = @"TeakCurrentSessionMutex";

// Dedicated leaf lock serializing every addObserver/removeObserver on the process-shared
// deviceConfiguration singleton. Held directly across -init's three addObserver calls and
// -detachDeviceConfigurationObservers' three removeObserver calls, so add/remove serialization is
// verifiable by reading this one lock's use sites — not by tracing which callers happen to hold
// another lock. KVO add/remove is not thread-safe (concurrent add/remove on the shared object corrupts
// its per-object observation info), so all of it must be serialized. Every add/remove site also runs
// under currentSessionMutex, so this token is belt-and-suspenders; its job is to make the
// serialization a local, grep-verifiable fact.
//
// A dedicated token, NOT @synchronized(self): self is entangled with currentSessionMutex (the class
// methods acquire currentSessionMutex and call into self-synchronized session code, and the
// currentState KVO handler runs under @synchronized(self)). Routing KVO add/remove through self —
// which runs under currentSessionMutex at every replacement site — would couple it to that
// self↔currentSessionMutex ordering. A dedicated token stays out of it, and it is a true leaf: the
// only work done while it is held is addObserver/removeObserver (options New|Old, never Initial),
// which fire no synchronous observeValueForKeyPath:, so nothing that takes self or currentSessionMutex
// runs under it.
static NSString* const deviceConfigurationObserverMutex = @"io.teak.sdk.deviceConfigurationObserverMutex";

NSString* const TeakOptedIn = @"opted_in";
NSString* const TeakOptedOut = @"opted_out";
NSString* const TeakAvailable = @"available";

extern BOOL TeakLink_HandleDeepLink(NSURL* deepLink);
extern BOOL TeakLink_WillHandleDeepLink(NSURL* deepLink);

@interface TeakSession ()
// currentState/previousState are atomic: these state-machine fields are read in the
// currentSessionMutex lock domain (the class methods) but written under @synchronized(self)
// in -setState:. previousState is additionally written in the -sendUserIdentifier request
// callback, under currentSessionMutex rather than the self-lock. atomic accessors prevent a
// torn read across those boundaries.
@property (strong, atomic, readwrite) TeakState* currentState;
@property (strong, atomic) TeakState* previousState;
@property (strong, nonatomic) NSDate* startDate;
@property (strong, nonatomic) NSDate* endDate;
// countryCode/userProfile/serverSessionId are reassigned in the identify-reply request callback
// (below) while read cross-thread by the heartbeat queue and the duration-report background block.
// atomic accessors hand those readers a retained snapshot so a concurrent reassignment can't free
// the value out from under them (nonatomic strong reassignment releases the prior object mid-read).
@property (strong, atomic) NSString* countryCode;
@property (strong, nonatomic) dispatch_queue_t heartbeatQueue;
@property (strong, nonatomic) dispatch_source_t heartbeat;
// Same cross-thread reassignment race as countryCode above.
@property (strong, atomic) TeakLaunchDataOperation* launchDataOperation;
@property (nonatomic) BOOL launchAttributionProcessed;
// facebookAccessToken is reassigned lock-free in -handleEvent: (arbitrary thread, e.g. the
// Facebook SDK's own callback) while sendUserIdentifier reads it under @synchronized(self) — that
// lock doesn't cover the writer, so it's the same hazard as countryCode above.
@property (strong, atomic) NSString* facebookAccessToken;

@property (strong, nonatomic, readwrite) NSString* userId;
@property (strong, nonatomic, readwrite) NSString* facebookId;
@property (strong, nonatomic, readwrite) NSString* sessionId;
@property (strong, nonatomic, readwrite) TeakAppConfiguration* appConfiguration;
@property (strong, nonatomic, readwrite) TeakDeviceConfiguration* deviceConfiguration;
@property (strong, nonatomic, readwrite) TeakRemoteConfiguration* remoteConfiguration;

// Same cross-thread reassignment race as countryCode above.
@property (strong, atomic, readwrite) TeakChannelStatus* _Nonnull emailStatus;
@property (strong, atomic, readwrite) TeakChannelStatus* _Nonnull pushStatus;
@property (strong, atomic, readwrite) TeakChannelStatus* _Nonnull smsStatus;

// Same cross-thread reassignment race as countryCode above.
@property (strong, atomic, readwrite) NSDictionary* additionalData;

// Same cross-thread reassignment race as countryCode above.
@property (strong, atomic, readwrite) TeakUserProfile* userProfile;

@property (nonatomic) BOOL userIdentificationSent;
// reportDurationBlock is stored under @synchronized(self) in the currentState handler, outside
// reportDurationMutex. atomic accessors keep the claim's read (under reportDurationMutex, not
// self) from retaining a pointer the store is releasing out from under it.
@property (strong, atomic) dispatch_block_t reportDurationBlock;
// Makes the duration-report block's "not canceled? mark sent" and -resetReportDurationBlock's
// "read sent, cancel, clear" mutually exclusive, so a reset either cancels the report before it
// claims or sees it as sent and resumes — never a sent /session_stop with no /session_resume.
// A dedicated per-session token, not self: the claim runs on a background queue, and keeping it
// off self keeps it out of the self<->currentSessionMutex ordering. It's a leaf — nothing taken
// under it acquires another lock.
@property (strong, nonatomic, readonly) NSObject* reportDurationMutex;
// Test-only: called inside the claim, after the cancel check passes and before the report is
// marked sent. Always nil in production.
@property (copy, atomic) void (^reportDurationClaimHook)(void);
// reportDurationSent/sessionVectorClock are C11 atomics, not ObjC `atomic` properties: the
// duration-report background block writes both under reportDurationMutex only, while
// sessionVectorClock is also incremented from the currentState observer's @synchronized(self).
// A plain assignment (identify-reply reset-to-0, init) is already a safe atomic store on this
// type. sessionVectorClock's `++` is a compound read-modify-write that neither a plain store nor
// an ObjC `atomic` property qualifier makes safe on its own — every increment site goes through
// -incrementSessionVectorClock/-markReportDurationSentAndIncrementSessionVectorClock below, which
// use atomic_fetch_add. reportDurationSent never participates in a read-modify-write of its own
// prior value, so plain atomic load/store fully covers it.
@property (nonatomic) atomic_bool reportDurationSent;
// Ends the background task holding the app awake for the pending /session_stop, or nil. Begun when
// the session goes Expiring; the report ends it once its send is done, or a reset ends it first.
// Only read or written under reportDurationMutex.
@property (copy, nonatomic) dispatch_block_t endReportTask;
// Same cross-thread reassignment race as countryCode above.
@property (strong, atomic) NSString* serverSessionId;
@property (nonatomic) atomic_int sessionVectorClock;

// Set once, under deviceConfigurationObserverMutex, when this session's observers on the shared
// deviceConfiguration are removed, so the removal happens exactly once. See
// -detachDeviceConfigurationObservers.
@property (nonatomic) BOOL deviceConfigurationObserversDetached;

@end

// Begins a background task and returns the block that ends it. The block ends the task at most
// once however often it's called, and iOS expiring the task calls it too.
dispatch_block_t TeakBeginBackgroundTask(NSString* name) {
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

@implementation TeakSession

DefineTeakState(Allocated, (@[ @"Created", @"Expiring" ]));
DefineTeakState(Created, (@[ @"Configured", @"Expiring" ]));
DefineTeakState(Configured, (@[ @"IdentifyingUser", @"Expiring" ]));
DefineTeakState(IdentifyingUser, (@[ @"UserIdentified", @"Expiring" ]));
DefineTeakState(UserIdentified, (@[ @"IdentifyingUser", @"Expiring" ]));
DefineTeakState(Expiring, (@[ @"Allocated", @"Created", @"Configured", @"IdentifyingUser", @"UserIdentified", @"Expired" ]));
DefineTeakState(Expired, (@[]));

+ (NSMutableArray*)whenUserIdIsReadyRunBlocks {
  static NSMutableArray* ret = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    ret = [[NSMutableArray alloc] init];
  });
  return ret;
}

// Waiting blocks from +whenUserIdIsOrWasReadyRunInline:, which are property writes. They're kept
// apart from whenUserIdIsReadyRunBlocks because the two are released on different terms. A write can
// run while the session is Expiring after being identified, and a waiting one has to run then so it
// can't land after a newer one. It also needs a loaded profile, and goes no further than the player it
// was made for. A waiting callback calls into the game, so it waits for UserIdentified.
+ (NSMutableArray*)whenUserIdIsOrWasReadyRunInlineBlocks {
  static NSMutableArray* ret = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    ret = [[NSMutableArray alloc] init];
  });
  return ret;
}

+ (NSMutableArray*)whenDeviceIsAwakeRunBlocks {
  static NSMutableArray* ret = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    ret = [[NSMutableArray alloc] init];
  });
  return ret;
}

+ (void)whenDeviceIsAwakeRun:(nonnull void (^)(void))block {
  @synchronized(currentSessionMutex) {
    if (currentSession.currentState != [TeakSession Expiring] && currentSession.currentState != [TeakSession Expired]) {
      dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        block();
      });
    } else {
      [[TeakSession whenDeviceIsAwakeRunBlocks] addObject:[block copy]];
    }
  }
}

+ (void)whenUserIdIsReadyRun:(nonnull UserIdReadyBlock)block {
  @synchronized(currentSessionMutex) {
    if (currentSession != nil && currentSession.currentState == [TeakSession UserIdentified]) {
      // Bind to a local so the async block captures the session that was current
      // under the lock. Reading the currentSession global from inside the block
      // would re-read it after the lock is released, racing with reassignment.
      TeakSession* session = currentSession;
      dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        block(session);
      });
    } else {
      [[TeakSession whenUserIdIsReadyRunBlocks] addObject:[block copy]];
    }
  }
}

+ (void)whenUserIdIsOrWasReadyRun:(nonnull UserIdReadyBlock)block {
  @synchronized(currentSessionMutex) {
    if (currentSession != nil && (currentSession.currentState == [TeakSession UserIdentified] ||
                                  (currentSession.currentState == [TeakSession Expiring] &&
                                   currentSession.previousState == [TeakSession UserIdentified]))) {
      // Bind to a local so the async block captures the session that was current
      // under the lock. Reading the currentSession global from inside the block
      // would re-read it after the lock is released, racing with reassignment.
      TeakSession* session = currentSession;
      dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        block(session);
      });
    } else {
      [[TeakSession whenUserIdIsReadyRunBlocks] addObject:[block copy]];
    }
  }
}

+ (void)whenUserIdIsOrWasReadyRunInline:(nonnull UserIdReadyBlock)block {
  @synchronized(currentSessionMutex) {
    // Added before running, so this can't overtake a block that's still waiting.
    [[TeakSession whenUserIdIsOrWasReadyRunInlineBlocks] addObject:[block copy]];
    TeakSession* session = currentSession;
    TeakState* state = session.currentState;
    if (state == [TeakSession UserIdentified] ||
        (state == [TeakSession Expiring] && session.previousState == [TeakSession UserIdentified])) {
      [TeakSession runInlineBlocks:session];
    }
  }
}

// Runs the waiting inline blocks in the order they were added. The caller holds currentSessionMutex.
+ (void)runInlineBlocks:(nonnull TeakSession*)session {
  // They write to the profile, and a failed identify loads none. They wait for one that does.
  if (session.userProfile == nil) return;

  NSMutableArray* waiting = [TeakSession whenUserIdIsOrWasReadyRunInlineBlocks];
  NSArray* blocks = [waiting copy];
  [waiting removeAllObjects];
  for (UserIdReadyBlock block in blocks) {
    block(session);
  }
}

- (BOOL)setState:(nonnull TeakState*)newState {
  @synchronized(self) {
    if (self.currentState == newState) {
      TeakLog_i(@"session.same_state", @{@"state" : self.currentState.name});
      return YES;
    }

    if (![self.currentState canTransitionToState:newState]) {
      TeakLog_i(@"session.invalid_state", @{@"state" : self.currentState.name, @"new_state" : newState.name});
      return NO;
    }

    NSMutableArray* invalidValuesForTransition = [[NSMutableArray alloc] init];

    // Check the data that should be valid before transitioning to the next state. Perform any
    // logic that should occur on transition.
    if (newState == [TeakSession Created]) {
      if (self.startDate == nil) {
        [invalidValuesForTransition addObject:@[ @"startDate", @"nil" ]];
      } else if (self.appConfiguration == nil) {
        [invalidValuesForTransition addObject:@[ @"appConfiguration", @"nil" ]];
        //invalidValuesForTransition.add(new Object[]{"appConfiguration", "null"});
      } else if (self.deviceConfiguration == nil) {
        [invalidValuesForTransition addObject:@[ @"deviceConfiguration", @"nil" ]];
      }
    } else if (newState == [TeakSession IdentifyingUser]) {
      if (self.userId == nil) {
        [invalidValuesForTransition addObject:@[ @"userId", @"nil" ]];
      }
    }

    // Print out any invalid values
    if (invalidValuesForTransition.count > 0) {
      NSMutableDictionary* dict = [[NSMutableDictionary alloc] init];
      [dict setValue:self.currentState.name forKey:@"state"];
      [dict setValue:newState forKey:@"new_state"];
      for (NSArray* elem in invalidValuesForTransition) {
        [dict setValue:elem[1] forKey:elem[0]];
      }
      TeakLog_e(@"session.invalid_values", dict);

      // Invalidate this session
      [self setState:[TeakState Invalid]];
      return NO;
    }

    self.previousState = self.currentState;
    self.currentState = newState;

    TeakLog_i(@"session.state", @{@"state" : self.currentState.name, @"old_state" : self.previousState.name});

    return YES;
  }
}

- (void)sendUserIdentifier {
  // This method is executed via an NSInvocationOperation
  @synchronized(self) {
    if ([self setState:[TeakSession IdentifyingUser]] == NO) {
      return;
    }

    TeakDataCollectionConfiguration* dataCollectionConfiguration = [[TeakConfiguration configuration] dataCollectionConfiguration];

    // Time zone
    NSTimeZone* timeZone = [NSTimeZone localTimeZone];
    float timeZoneOffset = (((float)[timeZone secondsFromGMT]) / 60.0f) / 60.0f;
    NSString* timeZoneString = [NSString stringWithFormat:@"%f", timeZoneOffset];
    if (timeZoneString == nil) {
      timeZoneString = @"unknown";
    }

    // Locale
    NSString* locale = nil;
    @try {
      locale = [[NSLocale preferredLanguages] objectAtIndex:0];
    } @catch (NSException* exception) {
      locale = @"unknown"; // TODO: report
    }

    NSMutableDictionary* payload = [NSMutableDictionary dictionaryWithDictionary:@{
      @"locale" : locale,
      @"timezone" : timeZoneString,
      @"timezone_id": timeZone.name
    }];

    // Kick off checking for push notification enabled
    payload[@"notifications_enabled"] = self.deviceConfiguration.notificationDisplayEnabled;
    payload[@"supports_content_extensions"] = @([[UNUserNotificationCenter currentNotificationCenter] supportsContentExtensions]);

    // Always send if ad tracking is limited, send empty string if it is limited (by either the game, or the OS)
    payload[@"ios_limit_ad_tracking"] = [NSNumber numberWithBool:!dataCollectionConfiguration.enableIDFA];
    // Single read: advertisingIdentifier is atomic but reassignable cross-thread, so the length
    // check and the use below must see the same value.
    NSString* advertisingIdentifier = self.deviceConfiguration.advertisingIdentifier;
    if ([advertisingIdentifier length] > 0 && dataCollectionConfiguration.enableIDFA) {
      payload[@"ios_ad_id"] = advertisingIdentifier;
    } else {
      payload[@"ios_ad_id"] = @"";
    }

    // Additional device information
    payload[@"device_num_cores"] = [NSNumber numberWithUnsignedInteger:self.deviceConfiguration.numberOfCores];
    payload[@"device_device_memory_in_bytes"] = [NSNumber numberWithUnsignedLongLong:self.deviceConfiguration.phyiscalMemoryInBytes];

    if (self.userIdentificationSent) {
      payload[@"do_not_track_event"] = @YES;
    }
    self.userIdentificationSent = YES;

    if (self.email != nil) {
      payload[@"email"] = self.email;
    }

    // Single read: same cross-thread reassignment hazard as advertisingIdentifier above.
    NSString* pushToken = self.deviceConfiguration.pushToken;
    if ([pushToken length] > 0 && dataCollectionConfiguration.enablePushKey) {
      payload[@"apns_push_key"] = pushToken;
      [payload addEntriesFromDictionary:[[Teak sharedInstance].pushState to_h]];
    } else {
      payload[@"apns_push_key"] = @"";
    }

    // Single read: same hazard as pushToken/advertisingIdentifier above.
    NSString* liveActivityPushToStartToken = self.deviceConfiguration.liveActivityPushToStartToken;
    if ([liveActivityPushToStartToken length] > 0 && dataCollectionConfiguration.enablePushKey) {
      payload[@"live_activity_push_to_start_key"] = liveActivityPushToStartToken;
    }

    if (!self.appConfiguration.sdk5Behaviors) {
      if (dataCollectionConfiguration.enableFacebookAccessToken) {
        // Single read: facebookAccessToken is atomic but can still be reassigned between two
        // reads (handleEvent: writes it lock-free off this method's thread), so the nil-check and
        // the payload use below must see the same value as the lazy-init above. Without this, a
        // reassignment to nil between the two live reads would insert nil into payload, which
        // throws on NSMutableDictionary.
        NSString* facebookAccessToken = self.facebookAccessToken;
        if (facebookAccessToken == nil) {
          facebookAccessToken = [FacebookAccessTokenEvent currentUserToken];
          self.facebookAccessToken = facebookAccessToken;
        }

        if (facebookAccessToken != nil) {
          payload[@"access_token"] = facebookAccessToken;
        }
      }
    }

    if (self.facebookId != nil) {
      payload[@"facebook_id"] = self.facebookId;
    }

    // Then add the attribution, then send request
    // The launchDataOperation is a dependency for this operation, so it should always be ready.
    // Single read: launchDataOperation is atomic but can still be reassigned between reads, so the
    // nil-check, .isFinished, and .result use below must all see the same value.
    TeakLaunchDataOperation* launchDataOperation = self.launchDataOperation;
    if (launchDataOperation && launchDataOperation.isFinished) {
      [payload addEntriesFromDictionary:[launchDataOperation.result sessionAttribution]];
    }

    TeakLog_i(@"session.identify_user", @{@"userId" : self.userId, @"timezone" : [NSString stringWithFormat:@"%f", timeZoneOffset], @"locale" : [[NSLocale preferredLanguages] objectAtIndex:0]});

    __weak typeof(self) weakSelf = self;
    TeakRequest* request = [TeakRequest requestWithSession:self
                                               forEndpoint:[NSString stringWithFormat:@"/games/%@/users.json", self.appConfiguration.appId]
                                               withPayload:payload
                                                    method:TeakRequest_POST
                                                  callback:^(NSDictionary* reply) {
                                                    __strong typeof(self) blockSelf = weakSelf;
                                                    if (blockSelf == nil) return;

                                                    bool logLocal = [reply[@"verbose_logging"] boolValue];
                                                    bool logRemote = [reply[@"log_remote"] boolValue];
                                                    [[TeakConfiguration configuration].debugConfiguration setLogLocal:logLocal logRemote:logRemote];

                                                    [Teak sharedInstance].enableDebugOutput |= logLocal;
                                                    [Teak sharedInstance].enableRemoteLogging |= logRemote;

                                                    blockSelf.countryCode = reply[@"country_code"];

                                                    [blockSelf userProfileReceived:reply[@"user_profile"]];

                                                    // Deep link
                                                    if (reply[@"deep_link"]) {
                                                      NSString* deepLink = reply[@"deep_link"];
                                                      NSURL* url = [NSURL URLWithString:deepLink];
                                                      TeakLaunchData* dispatched = nil;
                                                      TeakLaunchData* updated = nil;
                                                      // The lock the launch is dispatched under, so it's either dispatched with
                                                      // this link or already gone without it.
                                                      @synchronized(blockSelf) {
                                                        TeakLaunchDataOperation* launchDataOperation = blockSelf.launchDataOperation;
                                                        if (url && launchDataOperation != nil) {
                                                          NSString* payloadLaunchLink = payload[@"launch_link"];
                                                          NSURL* launchLink = payloadLaunchLink == nil || payloadLaunchLink == ((NSString*)[NSNull null]) ? nil : [NSURL URLWithString:payloadLaunchLink];
                                                          if (blockSelf.launchAttributionProcessed) dispatched = launchDataOperation.result;
                                                          blockSelf.launchDataOperation = [launchDataOperation updateDeepLink:url withLaunchLink:launchLink];
                                                          updated = blockSelf.launchDataOperation.result;
                                                        }
                                                      }
                                                      TeakLog_i(@"deep_link.processed", deepLink);
                                                      if (dispatched != nil) [blockSelf dispatchLateLaunchData:updated after:dispatched];
                                                    }

                                                    // Additional data
                                                    if (reply[@"additional_data"]) {
                                                      blockSelf.additionalData = reply[@"additional_data"];
                                                      TeakLog_i(@"additional_data.received", blockSelf.additionalData);
                                                      [AdditionalDataEvent additionalDataReceived:blockSelf.additionalData];
                                                    }

                                                    // Opt Out State
                                                    if (reply[@"opt_out_states"]) {
                                                      blockSelf.emailStatus = [[TeakChannelStatus alloc] initWithDictionary:reply[@"opt_out_states"][@"email"]];
                                                      blockSelf.pushStatus = [[TeakChannelStatus alloc] initWithDictionary:reply[@"opt_out_states"][@"push"]];
                                                      blockSelf.smsStatus = [[TeakChannelStatus alloc] initWithDictionary:reply[@"opt_out_states"][@"sms"]];
                                                    }

                                                    if(reply[@"session_id"]) {
                                                      blockSelf.serverSessionId = reply[@"session_id"];
                                                      blockSelf.sessionVectorClock = 0;
                                                    }

                                                    [blockSelf dispatchUserDataEvent];

                                                    // Assign new state
                                                    // Prevent warning for 'do_not_track_event'
                                                    // Under the lock the lifecycle transitions take, so the app can't go to the
                                                    // background or return between reading the state and acting on it.
                                                    @synchronized(currentSessionMutex) {
                                                      if (blockSelf.currentState == [TeakSession Expiring]) {
                                                        blockSelf.previousState = [TeakSession UserIdentified];
                                                        // No transition, so nothing drains the waiting property writes. Run
                                                        // them here, or they're lost if the app is closed before it returns.
                                                        [TeakSession runInlineBlocks:blockSelf];
                                                      } else if (blockSelf.currentState != [TeakSession UserIdentified]) {
                                                        [blockSelf setState:[TeakSession UserIdentified]];
                                                      } else {
                                                        // Already identified, by an attempt that failed, so no
                                                        // transition runs the writes waiting for this profile.
                                                        [TeakSession runInlineBlocks:blockSelf];
                                                      }
                                                    }
                                                  }];

    // The launch callbacks and everything queued for a user wait on this, so a failure moves the
    // session on while the retries carry on.
    request.repliesOnFirstFailure = YES;
    [request send];
  }
}

// The /users.json request holds this session until its reply runs, so a reply can arrive after the
// session expired and was replaced. An expired session gets no profile: the profile holds the session,
// so attaching one would keep alive a session that expiry means to release. Expired is set under this
// same lock, so a reply can't slip in between the check and the transition.
//
// A failed identify carries no profile, so it neither replaces a loaded one nor installs an empty one.
- (void)userProfileReceived:(nullable NSDictionary*)userProfile {
  if (userProfile == nil) return;
  @synchronized(self) {
    if (self.currentState == [TeakSession Expired]) return;
    self.userProfile = [[TeakUserProfile alloc] initForSession:self withDictionary:userProfile];
  }
}

- (void)sendHeartbeat {
  // Single read: countryCode is atomic but can still be reassigned between two reads, so the
  // nil-check and the use below must see the same value.
  NSString* countryCode = self.countryCode;
  NSString* urlString = [NSString stringWithFormat:
                                      @"https://%@/ping?game_id=%@&api_key=%@&sdk_version=%@&sdk_platform=%@&app_version=%@%@&buster=%08x",
                                      kTeakHostname,
                                      TeakURLEscapedString(self.appConfiguration.appId),
                                      TeakURLEscapedString(self.userId),
                                      TeakURLEscapedString([Teak sharedInstance].sdkVersion),
                                      TeakURLEscapedString(self.deviceConfiguration.platformString),
                                      TeakURLEscapedString(self.appConfiguration.appVersion),
                                      countryCode == nil ? @"" : [NSString stringWithFormat:@"&country_code=%@", countryCode],
                                      arc4random()];

  NSURLRequest* request = [NSURLRequest requestWithURL:[NSURL URLWithString:urlString]
                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                       timeoutInterval:120];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  [NSURLConnection sendSynchronousRequest:request
                        returningResponse:nil
                                    error:nil];
#pragma clang diagnostic pop
}

- (TeakSession*)init {
  self = [super init];
  if (self) {
    TeakConfiguration* configuration = [TeakConfiguration configuration];

    self.currentState = [TeakSession Allocated];
    self.startDate = [[NSDate alloc] init];
    self.appConfiguration = configuration.appConfiguration;
    self.deviceConfiguration = configuration.deviceConfiguration;
    self.serverSessionId = nil;
    self.sessionVectorClock = 0;
    _reportDurationMutex = [[NSObject alloc] init];

    // Assign unattributed launch at init
    TeakLaunchDataOperation* launchDataOperation = [TeakLaunchDataOperation unattributed];
    self.launchDataOperation = launchDataOperation;
    [[Teak sharedInstance].operationQueue addOperation:launchDataOperation];

    CFUUIDRef theUUID = CFUUIDCreate(NULL);
    CFStringRef string = CFUUIDCreateString(NULL, theUUID);
    CFRelease(theUUID);
    self.sessionId = [(__bridge NSString*)string stringByReplacingOccurrencesOfString:@"-" withString:@""];
    CFRelease(string);

    self.emailStatus = [TeakChannelStatus unknown];
    self.pushStatus = [TeakChannelStatus unknown];
    self.smsStatus = [TeakChannelStatus unknown];

    // Serialize the shared-deviceConfiguration adds through the dedicated observer lock, ordering them
    // against every remove on the same object under one grep-verifiable lock. currentState below is
    // observed on self (per-session), so it stays outside the lock and is torn down in -dealloc.
    @synchronized(deviceConfigurationObserverMutex) {
      RegisterKeyValueObserverFor(self.deviceConfiguration, advertisingIdentifier);
      RegisterKeyValueObserverFor(self.deviceConfiguration, pushToken);
      RegisterKeyValueObserverFor(self.deviceConfiguration, liveActivityPushToStartToken);
    }
    RegisterKeyValueObserverFor(self, currentState);

    [TeakEvent addEventHandler:self];

    [self setState:[TeakSession Created]];
  }
  return self;
}

- (TeakSession*)initWithSession:(nullable TeakSession*)session {
  self = [self init];
  if (self) {
    if (session != nil) {
      self.userId = session.userId;
      self.facebookAccessToken = session.facebookAccessToken;
    }
  }
  return self;
}

- (void)dealloc {
  // This observer is only registered in the 'Created' state
  if ([self currentState] == [TeakSession Created]) {
    UnRegisterKeyValueObserverFor(self.remoteConfiguration, hostname);
  }
  // A session frees only after expiring, which has already detached its deviceConfiguration
  // observers and removed it from the event-handler set.
  UnRegisterKeyValueObserverFor(self, currentState);
}

// Remove this session's observers on the shared deviceConfiguration singleton, serialized on
// deviceConfigurationObserverMutex — the same lock -init holds while adding them, so every add and
// remove on the shared object is mutually serialized (see that lock's declaration for why it's a
// dedicated leaf token rather than @synchronized(self)). Only the deviceConfiguration observers are
// handled here; a session's other observers (its own currentState and its per-session
// remoteConfiguration) are not shared across sessions, so they stay in -dealloc.
//
// Called at each session replacement, under currentSessionMutex, so removal is deterministic and
// can't race a newer session's addObserver on this same object. The flag makes removal idempotent,
// since a second remove throws "not registered as an observer".
- (void)detachDeviceConfigurationObservers {
  @synchronized(deviceConfigurationObserverMutex) {
    if (self.deviceConfigurationObserversDetached) return;
    self.deviceConfigurationObserversDetached = YES;

    UnRegisterKeyValueObserverFor(self.deviceConfiguration, advertisingIdentifier);
    UnRegisterKeyValueObserverFor(self.deviceConfiguration, pushToken);
    UnRegisterKeyValueObserverFor(self.deviceConfiguration, liveActivityPushToStartToken);
  }
}

// End-of-life cleanup, run once from the Expired transition. Expired is terminal, and every path into
// it replaces the session, so nothing routes new work here afterwards.
//
// Releases what keeps the session alive. The shared event-handler set holds its handlers strongly, and
// the userProfile holds the session back (a TeakUserProfile is a TeakRequest, which retains its
// session), so either one alone keeps the session from ever freeing. The Expiring transition has
// already captured the profile for its final send.
//
// The profile is released on the operation queue, behind any attribute write or send already queued
// there. Work that captured the profile itself — a pending send, a scheduled retry — keeps it, and the
// session, alive until that work runs.
//
// Runs inside the currentState handler's @synchronized(self), with currentSessionMutex held by every
// caller of the Expired transition. What it takes under those must stay a leaf lock or an async hop.
// currentSession still holds the session here, so removing it from the handler set can't free it
// mid-call.
- (void)didExpire {
  // Idempotent, and a no-op where the replacement site already detached before expiring the session.
  [self detachDeviceConfigurationObservers];
  [TeakEvent removeEventHandler:self];
  dispatch_async([Teak operationQueue], ^{
    self.userProfile = nil;
  });
}

- (void)handleEvent:(TeakEvent*)event {
  switch (event.type) {
    case FacebookAccessToken: {
      id oldValue = self.facebookAccessToken;
      id newValue = ((FacebookAccessTokenEvent*)event).accessToken;
      if (oldValue != newValue && (TeakNSNullOrNil(oldValue) || ![newValue isEqualToString:oldValue])) {
        self.facebookAccessToken = newValue;
        [self identifyUserInfoHasChanged];
      }
    } break;
    default:
      break;
  }
}

- (NSOperation*)identifyUserOperation {
  NSOperation* identifyUserOperation = [[NSInvocationOperation alloc] initWithTarget:self selector:@selector(sendUserIdentifier) object:nil];
  // Single read: launchDataOperation is atomic but can still be reassigned between the nil-check
  // and the dependency add below.
  TeakLaunchDataOperation* launchDataOperation = self.launchDataOperation;
  if (launchDataOperation) {
    [identifyUserOperation addDependency:launchDataOperation];
  }
  return identifyUserOperation;
}

// Dispatches a resolved launch's attribution: reward, notification, deep link, and the app-launch
// summary. Every hop acquires currentSessionMutex (via whenUserIdIsReadyRun / the TeakLink
// operation), so this runs with the session self-lock released — the currentState KVO handler does
// the one-shot guard + launchData capture under @synchronized(self), then dispatches here off it.
- (void)dispatchLaunchAttributionEvents:(nonnull TeakLaunchData*)launchData {
  if ([launchData isKindOfClass:[TeakAttributedLaunchData class]]) {
    TeakAttributedLaunchData* attributedLaunchData = (TeakAttributedLaunchData*)launchData;

    // Check for a reward, and dispatch
    [TeakSession checkLaunchDataForRewardAndDispatchEvents:attributedLaunchData];

    [TeakSession checkLaunchDataForNotificationAndDispatchEvents:attributedLaunchData];
  }

  // Check for a deep link, and dispatch
  [TeakSession checkLaunchDataForDeepLinkAndDispatchEvents:launchData];

  // Always send out an app launch
  [TeakSession whenUserIdIsReadyRun:^(TeakSession* session) {
    [[NSNotificationCenter defaultCenter] postNotificationName:TeakPostLaunchSummary
                                                        object:session
                                                      userInfo:[launchData to_h]];
  }];
}

// A retried identify can bring a deep link after the launch was dispatched. It's followed if the launch
// had none to follow, with the reward and notification that come with it if the launch had no
// attribution, so nothing is claimed twice. The post-launch summary isn't repeated.
- (void)dispatchLateLaunchData:(nonnull TeakLaunchData*)launchData after:(nonnull TeakLaunchData*)dispatched {
  BOOL wasAttributed = [dispatched isKindOfClass:[TeakAttributedLaunchData class]];
  // The links +checkLaunchDataForDeepLinkAndDispatchEvents: follows.
  BOOL followedLink = wasAttributed ? ((TeakAttributedLaunchData*)dispatched).deepLink != nil : TeakLink_WillHandleDeepLink(dispatched.launchUrl);
  if (followedLink) {
    TeakLog_i(@"deep_link.dropped_late", @{});
    return;
  }

  [TeakSession whenUserIdIsReadyRun:^(TeakSession* session) {
    // A newer launch has replaced this one.
    if (session != self) return;

    if (!wasAttributed && [launchData isKindOfClass:[TeakAttributedLaunchData class]]) {
      TeakAttributedLaunchData* attributedLaunchData = (TeakAttributedLaunchData*)launchData;
      [TeakSession checkLaunchDataForRewardAndDispatchEvents:attributedLaunchData];
      [TeakSession checkLaunchDataForNotificationAndDispatchEvents:attributedLaunchData];
    }
    [TeakSession checkLaunchDataForDeepLinkAndDispatchEvents:launchData];
  }];
}

+ (void)registerStaticEventListeners {
  static id<TeakEventHandler> handler = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    handler = [TeakEventBlockHandler handlerWithBlock:^(TeakEvent* _Nonnull event) {
      switch (event.type) {
        case UserIdentified: {
          UserIdEvent* userIdEvent = (UserIdEvent*)event;
          TeakConfiguration* configuration = [TeakConfiguration configuration];
          if (configuration != nil) {
            [configuration.dataCollectionConfiguration addConfigurationFromDeveloper:userIdEvent.userConfiguration];
          }

          [TeakSession setUserId:userIdEvent.userId andEmail:userIdEvent.userConfiguration.email andFacebookId:userIdEvent.userConfiguration.facebookId];
        } break;
        case LifecycleActivate: {
          [TeakSession applicationDidBecomeActive];
        } break;
        case LifecycleDeactivate: {
          [TeakSession applicationWillResignActive];
        } break;
        case Logout: {
          [TeakSession logoutReusingCurrentSession:false];
        } break;
        default:
          break;
      }
    }];
  });
  [TeakEvent addEventHandler:handler];
}

+ (void)logoutReusingCurrentSession:(BOOL)reuseSession {
  @synchronized(currentSessionMutex) {
    // Live activity tokens are registered per user, so the next user must register them again.
    [[TeakLiveActivityTokenCache sharedCache] reset];

    // Property writes still waiting are the outgoing player's, and left queued they'd be applied to the
    // next one. With no player yet, they're for whoever identifies first.
    if (currentSession.userId != nil) {
      [[TeakSession whenUserIdIsOrWasReadyRunInlineBlocks] removeAllObjects];
    }

    // Hold the outgoing session's own monitor across its teardown. The two -setState: calls below each
    // self-synchronize individually, but only locking the session across the pair keeps another
    // thread's @synchronized(self) work — e.g. an in-flight hostname KVO callback firing
    // -setState:Configured — from interleaving between Expiring and Expired. Expiring→Configured is a
    // legal transition; the following Expired would then be rejected (Configured has no Expired
    // successor), leaving the outgoing session stuck un-expired.
    @synchronized(currentSession) {
      TeakSession* newSession = nil;
      if (reuseSession) {
        newSession = [[TeakSession alloc] initWithSession:currentSession];
      } else {
        newSession = [[TeakSession alloc] init];
      }

      [currentSession detachDeviceConfigurationObservers];

      [currentSession setState:[TeakSession Expiring]];
      [currentSession setState:[TeakSession Expired]];

      currentSession = newSession;
    }
  }
}

+ (void)setUserId:(nonnull NSString*)userId andEmail:(nullable NSString*)email andFacebookId:(nullable NSString*)facebookId {
  if (userId.length == 0) {
    TeakLog_e(@"session", @"userId cannot be nil or empty.");
    return;
  }

  @synchronized(currentSessionMutex) {
    [TeakSession currentSession];
    @synchronized(currentSession) {
      if (currentSession.userId != nil && ![currentSession.userId isEqualToString:userId]) {
        [TeakSession logoutReusingCurrentSession:true];
      }

      BOOL needsIdentifyUser = (currentSession.currentState == [TeakSession Configured]);
#define CURRENT_SESSION_STATE_IS_IDENTIFIED (currentSession.currentState == [TeakSession IdentifyingUser] || currentSession.currentState == [TeakSession UserIdentified])
      if (!TeakStringsAreEqualConsideringNSNull(currentSession.email, email) && CURRENT_SESSION_STATE_IS_IDENTIFIED) {
        needsIdentifyUser = YES;
      }
      if (!TeakStringsAreEqualConsideringNSNull(currentSession.facebookId, facebookId) && CURRENT_SESSION_STATE_IS_IDENTIFIED) {
        needsIdentifyUser = YES;
      }
#undef CURRENT_SESSION_STATE_IS_IDENTIFIED

      currentSession.userId = userId;
      currentSession.email = email;
      currentSession.facebookId = facebookId;

      if (needsIdentifyUser) {
        [[Teak sharedInstance].operationQueue addOperation:[currentSession identifyUserOperation]];
      }
    }
  }
}

+ (void)applicationDidBecomeActive {
  @synchronized(currentSessionMutex) {
    [TeakSession currentSession];

    if (currentSession.currentState == [TeakSession Expiring]) {
      [currentSession setState:currentSession.previousState];
    }

    // Process WhenDeviceIsAwakeRun queue
    NSMutableArray* blocks = [TeakSession whenDeviceIsAwakeRunBlocks];
    for (void (^block)(void) in blocks) {
      dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        block();
      });
    }
    [blocks removeAllObjects];
  }
}

+ (void)applicationWillResignActive {
  @synchronized(currentSessionMutex) {
    [currentSession setState:[TeakSession Expiring]];
  }
}

+ (void)didLaunchWithData:(nonnull TeakLaunchDataOperation*)launchDataOperation {
  // Invariant: this path must stay off-main-safe. It already runs off-main today
  // (NSURLSession / remote-config completions and IDFA/pushToken KVO drive these
  // transitions), and -[Teak processDeferredDeepLink:] additionally promises callers
  // any-thread access and feeds through here. Keep main-affine work inside dispatched
  // blocks.
  @synchronized(currentSessionMutex) {
    // Call getCurrentSession() so the null || Expired logic stays in one place
    [TeakSession currentSession];

    // If there's already an active session, then create a new one
    if (currentSession.currentState != [TeakSession Allocated] &&
        currentSession.currentState != [TeakSession Created]) {

      TeakSession* oldSession = currentSession;
      currentSession = [[TeakSession alloc] initWithSession:oldSession];

      // Hold the outgoing session's own monitor across its teardown. The two -setState: calls each
      // self-synchronize individually, but only locking the session across the pair keeps a concurrent
      // @synchronized(self) -setState: from interleaving a legal Expiring->Configured between Expiring
      // and Expired; the following Expired would then be rejected (Configured has no Expired successor),
      // leaving the outgoing session stuck un-expired. On this path the interleave is not reachable
      // today — the outgoing session is never in Created here, so its hostname observer (the only
      // producer of -setState:Configured) is already detached — so this is defense-parity: kept
      // symmetric with +logoutReusingCurrentSession:'s identical teardown so the asymmetry can't
      // become a latent bug if that observer lifecycle ever changes.
      @synchronized(oldSession) {
        [oldSession detachDeviceConfigurationObservers];
        [oldSession setState:[TeakSession Expiring]];
        [oldSession setState:[TeakSession Expired]];
      }
    }

    // Assign launch data
    currentSession.launchDataOperation = launchDataOperation;

    // This will use launchData as a dependency for an identify user operation, if
    // an identify user is needed.
    [currentSession identifyUserInfoHasChanged];

    // Enqueue processing the launch data
    [[Teak sharedInstance].operationQueue addOperation:launchDataOperation];
  }
}

+ (TeakSession*)currentSession {
  @synchronized(currentSessionMutex) {
    if (currentSession == nil || [currentSession hasExpired]) {
      TeakSession* oldSession = currentSession;
      currentSession = [[TeakSession alloc] initWithSession:oldSession];
    }
    return currentSession;
  }
}

+ (nullable TeakSession*)currentSessionOrNil {
  @synchronized(currentSessionMutex) {
    return currentSession;
  }
}

- (void)identifyUserInfoHasChanged {
  [TeakSession whenDeviceIsAwakeRun:^{
    // If identify user is in progress, wait for it to complete
    TeakState* thisSessionState = nil;
    @synchronized(self) {
      thisSessionState = self.currentState;
    }
    while (thisSessionState == [TeakSession IdentifyingUser]) {
      sleep(1);
      @synchronized(self) {
        thisSessionState = self.currentState;
      }
    }

    // Re-send identify user if needed
    @synchronized(self) {
      if (self.userIdentificationSent) {
        [[Teak sharedInstance].operationQueue addOperation:[self identifyUserOperation]];
      }
    }
  }];
}

+ (void)checkLaunchDataForRewardAndDispatchEvents:(nonnull TeakAttributedLaunchData*)launchData {
  if (launchData.rewardId == nil) return;

  [TeakReward rewardForRewardId:launchData.rewardId
                     onComplete:^(TeakReward* reward) {
                       if (reward.json != nil) {
                         NSMutableDictionary* userInfo = [[NSMutableDictionary alloc] initWithDictionary:[launchData to_h]];
                         [userInfo addEntriesFromDictionary:reward.json];

                         [TeakSession whenUserIdIsReadyRun:^(TeakSession* session) {
                           [[NSNotificationCenter defaultCenter] postNotificationName:TeakOnReward
                                                                               object:session
                                                                             userInfo:userInfo];
                         }];
                       }
                     }];
}

+ (void)checkLaunchDataForNotificationAndDispatchEvents:(nonnull TeakAttributedLaunchData*)launchData {
  if (![launchData isKindOfClass:[TeakNotificationLaunchData class]]) return;

  [TeakSession whenUserIdIsReadyRun:^(TeakSession* session) {
    [[NSNotificationCenter defaultCenter] postNotificationName:TeakNotificationAppLaunch
                                                        object:session
                                                      userInfo:[launchData to_h]];
  }];
}

+ (void)checkLaunchDataForDeepLinkAndDispatchEvents:(nonnull TeakLaunchData*)launchData {
  @try {
    // This is an attributed launch, it came from a Teak source
    if ([launchData isKindOfClass:[TeakAttributedLaunchData class]]) {
      TeakAttributedLaunchData* attributedLaunchData = (TeakAttributedLaunchData*)launchData;

      // If this was a RewardLink send the appropriate event
      if ([attributedLaunchData isKindOfClass:[TeakRewardlinkLaunchData class]]) {
        [TeakSession whenUserIdIsReadyRun:^(TeakSession* session) {
          [[NSNotificationCenter defaultCenter] postNotificationName:TeakLaunchedFromLink
                                                              object:session
                                                            userInfo:[launchData to_h]];
        }];
      }

      // If TeakLinks will not handle the deep link, then it's an external deep link and
      // so we should launch an intent with it
      if (attributedLaunchData.deepLink != nil && !TeakLink_WillHandleDeepLink(attributedLaunchData.deepLink)) {
        dispatch_async(dispatch_get_main_queue(), ^{
          // It is safe to do this even with links that are handled by Teak,
          // because the Teak delegate hooks check if the link was opened by the
          // host app and bail if it was. By doing this, we ensure that all links
          // are handled to application delegates even in cases where Teak failed
          // to hook the application delegate, e.g. Unity custom application
          // delegates.
          TeakOpenURLInApplication([UIApplication sharedApplication], attributedLaunchData.deepLink, @"deep_link.url_open_attempt");
        });
      } else {
        // Otherwise, handle the deep link
        TeakLink_HandleDeepLink(attributedLaunchData.deepLink);
      }
    } else {
      // If this is not an attributed launch, then we should check to see if TeakLinks can
      // do anything with the **launchLink**, because a customer may still want to use the
      // TeakLink system outside of the context of a Teak Reward Link, and that should still
      // function properly.
      TeakLink_HandleDeepLink(launchData.launchUrl);
    }
  } @finally {
  }
}

KeyValueObserverFor(TeakSession, TeakSession, currentState) {
  @synchronized(self) {
    if (oldValue == [TeakSession Created]) {
      UnRegisterKeyValueObserverFor(self.remoteConfiguration, hostname);
    }

    if (newValue == [TeakSession Created]) {
      self.remoteConfiguration = [[TeakRemoteConfiguration alloc] initForSession:self];
      RegisterKeyValueObserverFor(self.remoteConfiguration, hostname);
    } else if (newValue == [TeakSession Configured]) {
      dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (self.userId != nil) {
          [[Teak sharedInstance].operationQueue addOperation:[self identifyUserOperation]];
        }
      });
    } else if (newValue == [TeakSession UserIdentified]) {
      // Stop heartbeat, since UserIdentified->IdentifyingUser->UserIdentified
      if (self.heartbeat != nil) {
        dispatch_source_cancel(self.heartbeat);
      }
      self.heartbeat = nil;
      self.heartbeatQueue = nil;

      // Heartbeat queue
      self.heartbeatQueue = dispatch_queue_create("io.teak.sdk.heartbeat", NULL);

      // Heartbeat
      __weak typeof(self) weakSelf = self;
      self.heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.heartbeatQueue);
      dispatch_source_set_event_handler(self.heartbeat, ^{
        __strong typeof(self) blockSelf = weakSelf;
        [blockSelf sendHeartbeat];
      });

      dispatch_source_set_timer(self.heartbeat, dispatch_walltime(NULL, 0), self.remoteConfiguration.heartbeatInterval * NSEC_PER_SEC, 1ull * NSEC_PER_SEC);

      // Only start heartbeat if the interval is greater than zero
      if (self.remoteConfiguration.heartbeatInterval > 0) {
        dispatch_resume(self.heartbeat);
      }

      // Resolve the one-shot launch attribution under the self-lock: capture launch data for the
      // single transition that wins the guard; later transitions get nil and only drain the queue.
      // Single read: launchDataOperation is atomic but can still be reassigned between reads, so the
      // nil-check, .finished check, and .result use must all see the same value.
      TeakLaunchDataOperation* launchDataOperation = self.launchDataOperation;
      TeakLaunchData* attributionLaunchData = nil;
      if (launchDataOperation != nil && launchDataOperation.finished && !self.launchAttributionProcessed) {
        self.launchAttributionProcessed = YES;
        attributionLaunchData = launchDataOperation.result;
      }

      // Draining the whenUserIdIsReadyRun queue and dispatching launch attribution both acquire
      // currentSessionMutex. Taking it here, under the session self-lock, inverts against the
      // lifecycle class methods (currentSessionMutex → self-lock) and deadlocks when a lifecycle
      // transition overlaps this identify-reply transition. Hop off the self-lock first so
      // currentSessionMutex is only ever acquired with the self-lock released.
      dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // Process WhenUserIdIsReadyRun queue
        @synchronized(currentSessionMutex) {
          [TeakSession runInlineBlocks:self];

          NSMutableArray* blocks = [TeakSession whenUserIdIsReadyRunBlocks];
          for (UserIdReadyBlock block in blocks) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
              block(self);
            });
          }
          [blocks removeAllObjects];
        }

        // Process deep links and/or rewards
        if (attributionLaunchData != nil) {
          [self dispatchLaunchAttributionEvents:attributionLaunchData];
        }
      });

      // Send the server a "hey nevermind that" message if needed
      if (oldValue == [TeakSession Expiring]) {
        // Cancel any pending duration report
        if ([self resetReportDurationBlock]) {
          // The report duration got sent, so send a resume. sessionVectorClock++ is a
          // read-modify-write the duration-report block's own increment can race with, so it
          // goes through the atomic-fetch-add helper rather than the property's `++` sugar.
          int vectorClock = [self incrementSessionVectorClock];
          // Single read: same nil-check-then-use hazard as sendHeartbeat's countryCode above.
          NSString* serverSessionId = self.serverSessionId;
          NSDictionary* payload = @{
            @"session_id" : serverSessionId == nil ? @"null" : TeakURLEscapedString(serverSessionId),
            @"session_vector_clock": [NSNumber numberWithLong:vectorClock]
          };

          TeakRequest* request = [TeakRequest requestWithSession:self
                                                     forEndpoint:@"/session_resume"
                                                     withPayload:payload
                                                          method:TeakRequest_POST
                                                        callback:nil];
          [request send];
        }
      }
    } else if (newValue == [TeakSession Expiring]) {
      self.endDate = [[NSDate alloc] init];

      // Stop heartbeat, Expiring->Expiring is possible, so no invalid data here
      if (self.heartbeat != nil) {
        dispatch_source_cancel(self.heartbeat);
      }
      self.heartbeat = nil;
      self.heartbeatQueue = nil;

      // Send user profile out now, holding the app awake until that send is done
      [self.userProfile sendHoldingBackgroundTask];

      // Reset duraation report and set it
      if(self.serverSessionId != nil) {
        [self resetReportDurationBlock];
        // The stored block is only a cancellation token: a reset cancels it, and the report checks it
        // before sending. It captures nothing, so storing it can't form a cycle with the session. The
        // dispatched block isn't stored; it holds the session until the report has run.
        dispatch_block_t reportDurationBlock = dispatch_block_create(0, ^{
        });
        self.reportDurationBlock = reportDurationBlock;
        // The reset above ended any earlier report's task, so this is the only one open.
        dispatch_block_t endReportTask = TeakBeginBackgroundTask(@"io.teak.sdk.sessionStop");
        @synchronized(self.reportDurationMutex) {
          self.endReportTask = endReportTask;
        }
        dispatch_async([Teak sessionReportQueue], ^{
          if (dispatch_block_testcancel(reportDurationBlock)) {
            // The reset that canceled it has usually ended the task already; ending it twice is a no-op.
            endReportTask();
          } else {
            [self reportDurationEndingTask:endReportTask];
          }
        });
      }
    } else if (newValue == [TeakSession Expired]) {
      [self didExpire];
    }
  }
}

// Sends /session_stop, the "if you don't hear back from me, this session ended now" report, unless
// the pending report has been canceled or claimed in the meantime. `endTask` ends the background task
// begun when the session went Expiring. The send runs it once it's done, since the app can suspend
// with the request still in flight once the send returns. With nothing to send it runs here.
- (void)reportDurationEndingTask:(dispatch_block_t)endTask {
  // serverSessionId can be reassigned by the identify-reply callback on another queue at any
  // moment, so the nil-check and the later use below must see the same value — single-read it.
  NSString* serverSessionId = self.serverSessionId;
  int vectorClock = 0;
  if (serverSessionId != nil && [self claimReportDuration:&vectorClock]) {
    NSDictionary* payload = @{
      @"session_id" : TeakURLEscapedString(serverSessionId),
      @"session_duration_ms" : [NSNumber numberWithLong:[self.endDate timeIntervalSinceDate:self.startDate] * 1000],
      @"session_vector_clock" : [NSNumber numberWithLong:vectorClock]
    };

    TeakRequest* request = [TeakRequest requestWithSession:self
                                               forEndpoint:@"/session_stop"
                                               withPayload:payload
                                                    method:TeakRequest_POST
                                                  callback:nil];
    if (request != nil) {
      [request sendWithCompletionHandler:endTask];
      return;
    }
  }
  endTask();
}

// sessionVectorClock++ is a read-modify-write; the KVO observer's resume-path increment and the
// duration-report background block's increment can run concurrently on two different threads, so
// a plain atomic property (safe for single loads/stores, not for compound RMW) isn't enough. Every
// increment site goes through this or -markReportDurationSentAndIncrementSessionVectorClock, both
// of which use atomic_fetch_add on the underlying atomic_int. Returns the new (post-increment)
// value so callers don't need a second, separately-racy read of the property for their payload.
- (int)incrementSessionVectorClock {
  return atomic_fetch_add(&_sessionVectorClock, 1) + 1;
}

// Same atomicity requirement as -incrementSessionVectorClock, for the one call site that also
// needs to mark the duration report sent in the same breath. reportDurationSent itself never
// participates in a read-modify-write of its own prior value (resetReportDurationBlock's reset to
// NO is unconditional), so it doesn't need fetch-add — a plain atomic store below is sufficient.
- (int)markReportDurationSentAndIncrementSessionVectorClock {
  self.reportDurationSent = YES;
  return [self incrementSessionVectorClock];
}

// Called from -reportDurationEndingTask:. Returns YES (and the post-increment vector clock) if the current
// reportDurationBlock hasn't been canceled, marking the report sent. This tests whatever
// reportDurationBlock holds now — under a rapid Expiring re-transition that may be a newer token than
// the one the caller checked. Read once into a strong local: it
// retains the block across dispatch_block_testcancel and avoids testcancel(nil), which crashes.
- (BOOL)claimReportDuration:(int*)outVectorClock {
  @synchronized(self.reportDurationMutex) {
    dispatch_block_t block = self.reportDurationBlock;
    if (block == nil || dispatch_block_testcancel(block)) {
      return NO;
    }
    void (^hook)(void) = self.reportDurationClaimHook;
    if (hook != nil) {
      hook();
    }
    *outVectorClock = [self markReportDurationSentAndIncrementSessionVectorClock];
    return YES;
  }
}

// Cancels any pending duration report and returns whether one was already sent (so the caller owes
// the server a /session_resume). Shares reportDurationMutex with -claimReportDuration: so a report
// can't be claimed between reading reportDurationSent and canceling.
- (BOOL)resetReportDurationBlock {
  BOOL lastReportDurationSent;
  dispatch_block_t endReportTask;
  @synchronized(self.reportDurationMutex) {
    lastReportDurationSent = self.reportDurationSent;
    dispatch_block_t block = self.reportDurationBlock;
    if (block != nil) {
      dispatch_block_cancel(block);
      self.reportDurationBlock = nil;
    }
    self.reportDurationSent = NO;
    endReportTask = self.endReportTask;
    self.endReportTask = nil;
  }
  // The report this reset cancels, or has already sent, has no use for its task.
  if (endReportTask != nil) endReportTask();
  return lastReportDurationSent;
}

- (void)dispatchUserDataEvent {
  @synchronized(self) {
    TeakDataCollectionConfiguration* dataCollectionConfiguration = [[TeakConfiguration configuration] dataCollectionConfiguration];

    NSDictionary* pushRegistration = (NSDictionary*)[NSNull null];
    // Single read: same cross-thread reassignment hazard as sendUserIdentifier's pushToken.
    NSString* pushToken = self.deviceConfiguration.pushToken;
    if ([pushToken length] > 0 && dataCollectionConfiguration.enablePushKey) {
      pushRegistration = @{
        @"apns" : pushToken
      };
    }
    [UserDataEvent userDataReceived:self.additionalData
                        emailStatus:self.emailStatus
                         pushStatus:self.pushStatus
                          smsStatus:self.smsStatus
                   pushRegistration:pushRegistration
                deviceConfiguration:self.deviceConfiguration];
  }
}

- (void)optOutPushPreference:(NSString*)optOut {
  // TODO: The thing
}

- (void)optOutEmailPreference:(NSString*)optOut {
  // TODO: The thing
}

KeyValueObserverFor(TeakSession, TeakDeviceConfiguration, advertisingIdentifier) {
  TeakUnusedKVOValues;
  [self identifyUserInfoHasChanged];
}

KeyValueObserverFor(TeakSession, TeakDeviceConfiguration, pushToken) {
  TeakUnusedKVOValues;
  [self identifyUserInfoHasChanged];
}

KeyValueObserverFor(TeakSession, TeakDeviceConfiguration, liveActivityPushToStartToken) {
  TeakUnusedKVOValues;
  [self identifyUserInfoHasChanged];
}

KeyValueObserverFor(TeakSession, TeakDeviceConfiguration, notificationDisplayEnabled) {
  TeakUnusedKVOValues;
  [self identifyUserInfoHasChanged];
}

KeyValueObserverFor(TeakSession, TeakRemoteConfiguration, hostname) {
  TeakUnusedKVOValues;
  [self setState:[TeakSession Configured]];
}

- (BOOL)hasExpired {
  @synchronized(self) {
    if (self.currentState == [TeakSession Expiring] && [[[NSDate alloc] init] timeIntervalSinceDate:self.endDate] > TeakSameSessionDeltaSeconds) {
      [self setState:[TeakSession Expired]];
    }
    return self.currentState == [TeakSession Expired];
  }
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
KeyValueObserverSupported(TeakSession);
#pragma clang diagnostic pop

@end
