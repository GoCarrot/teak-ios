#pragma once

#import <stdatomic.h>

#import "TeakSession.h"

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
// (in TeakSession.m) while read cross-thread by the heartbeat queue and the duration-report background block.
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
// -incrementSessionVectorClock/-markReportDurationSentAndIncrementSessionVectorClock (TeakSession.m), which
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

// Defined in TeakSession.m; declared here so the race tests can drive them directly.
- (void)detachDeviceConfigurationObservers;
+ (void)logoutReusingCurrentSession:(BOOL)reuseSession;
- (int)incrementSessionVectorClock;
- (int)markReportDurationSentAndIncrementSessionVectorClock;
// The macro-generated currentState KVO handler (see KeyValueObserverFor in TeakSession.m).
- (void)_TeakSession_currentState_ChangedFrom:(id)oldValue to:(id)newValue;
@end
