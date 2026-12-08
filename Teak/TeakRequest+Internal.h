#import "TeakRequest.h"

// How long after its first attempt a send may still be retried, in seconds. The server dedupes a
// request_id for five minutes; this leaves room for the last attempt's own trip.
extern const NSTimeInterval TeakRequestMaxRetryAge;

// One logical send of a request, frozen when -send runs. A retry resends this, so it goes out
// with the same request_id and bytes however the request has changed since.
@interface TeakRequestSend : NSObject
@property (strong, nonatomic, readonly) TeakRequest* _Nonnull request;
@property (strong, nonatomic, readonly) NSString* _Nonnull requestId;
@property (strong, nonatomic, readonly) NSDictionary* _Nonnull payload;
@property (strong, nonatomic, readonly) NSString* _Nonnull stringToSign;
@property (strong, nonatomic, readonly) NSString* _Nonnull signature;
@property (strong, nonatomic, readonly) NSURLRequest* _Nonnull urlRequest;
@property (strong, nonatomic) NSDate* _Nullable sendDate;
// A retry is scheduled only from the reply to the attempt before it, so attempts never overlap.
@property (nonatomic) NSUInteger retries;
// mach_continuous_time() when it was first put on the wire, 0 until then. That clock keeps
// counting while the app is suspended and ignores changes to the device's date.
@property (atomic) uint64_t firstSendTime;
// Seconds since the first attempt, 0 before it.
@property (nonatomic, readonly) NSTimeInterval age;
// The reply to the last failed attempt, handed to the callback if the send ends while waiting to retry.
@property (atomic, strong) NSDictionary* _Nullable lastReplyPayload;
// YES from a failed attempt until its retry goes out. Guarded by @synchronized(self).
@property (nonatomic) BOOL waitingToRetry;
// Set by -supersede on a send in flight. Guarded by @synchronized(self).
@property (nonatomic, readonly) BOOL superseded;
// Set by -cancel. A cancelled send is never transmitted again, so a retry still waiting to fire
// is a no-op, and a reply to it is not retried.
@property (atomic, readonly) BOOL cancelled;
// The most recent attempt, so cancelling the send can cancel it.
@property (atomic, strong) NSURLSessionDataTask* _Nullable task;

- (nonnull instancetype)initWithRequest:(nonnull TeakRequest*)request;
// Cancels the attempt in flight and stops any retry still waiting to fire. Cancelling the task
// alone wouldn't reach those: a retry is a block on a timer, not a task.
- (void)cancel;
// For a send a newer one replaces. Waiting to retry, it's cancelled. In flight, the attempt is left
// to land; a good reply still reaches the callback, but a failure ends the send like a cancel.
- (void)supersede;
// Runs `completionHandler` once the send is done, or right away if it already is. Runs once per send
// whatever ends it, unlike the request's callback, which only runs for a reply.
- (void)addCompletionHandler:(nullable dispatch_block_t)completionHandler;
// Removes and returns the completion handlers not yet run, in the order they were added, so a send that
// replaces this one can run them instead.
- (nonnull NSArray<dispatch_block_t>*)takeCompletionHandlers;
- (nonnull NSDictionary*)to_h;
@end

@interface TeakRequest ()
// The latest send, in flight or waiting to retry. Weak: a request holds no send once it has
// finished, and a send holds its request. A request that is sent again can cancel it first.
@property (atomic, weak) TeakRequestSend* _Nullable currentSend;
@property (strong, nonatomic, readwrite) NSString* _Nonnull endpoint;
@property (strong, nonatomic, readwrite) NSDictionary* _Nonnull payload;
@property (copy, nonatomic, readwrite) TeakRequestResponse _Nullable callback;
@property (strong, nonatomic) NSString* _Nonnull hostname;
@property (strong, nonatomic) TeakSession* _Nonnull session;

@property (strong, nonatomic, readwrite) TeakBatchConfiguration* _Nonnull batch;
@property (strong, nonatomic, readwrite) TeakRetryConfiguration* _Nonnull retry;
@property (nonatomic, readwrite) BOOL blackhole;

@property (strong, nonatomic, readwrite) NSString* _Nonnull method;

// -send, plus a completion handler that runs once the send is done: after its last reply, when it's
// cancelled, or right away if nothing was handed to the network. A batch gates only in -send, so
// don't call this on one.
- (BOOL)sendWithCompletionHandler:(nullable dispatch_block_t)completionHandler;
// -sendWithCompletionHandler: for several completion handlers, run in order. Skips the gate a subclass puts in
// -sendWithCompletionHandler:, so call it on super from inside that gate.
- (BOOL)sendWithCompletionHandlers:(nonnull NSArray<dispatch_block_t>*)completionHandlers;

// Puts one send on the wire. -send builds a new send and transmits it; a retry transmits
// the same send again without going back through -send, so the gates subclasses put in
// -send or -sendWithCompletionHandler: (the profile's pending-update check, a batch's no-op) can't
// swallow it. Returns YES if the send was handed to the network, as -send does.
- (BOOL)transmitSend:(TeakRequestSend* _Nonnull)send;

// The reply to one transmission of `send`: retries it, or hands the reply to the callback.
- (void)response:(NSHTTPURLResponse* _Nullable)response payload:(NSDictionary* _Nullable)payload withError:(NSError* _Nullable)error forSend:(TeakRequestSend* _Nonnull)send;

- (nullable TeakRequest*)initWithSession:(nonnull TeakSession*)session forHostname:(nonnull NSString*)hostname withEndpoint:(nonnull NSString*)endpoint withPayload:(nonnull NSDictionary*)payload method:(nonnull NSString*)method callback:(nullable TeakRequestResponse)callback addCommonPayload:(BOOL)addCommonToPayload;

// Parse an HTTP response body into a reply dictionary. Always returns a
// dictionary — nil/empty/non-JSON/non-object bodies all collapse to @{} so
// downstream code (reply parsers, dictionary literals) never sees nil.
// On parse/shape failures, `*outError` (when provided) is set to a non-nil
// NSError so callers can surface the failure to logging. On nil/empty data
// or a successful parse, `*outError` is left unchanged.
+ (NSDictionary* _Nonnull)parseJSONResponseData:(NSData* _Nullable)data
                                          error:(NSError* _Nullable* _Nullable)outError;

// Resolve the user-facing title for a `report_client_error` payload.
// Returns the dict's "title" when present and a string, otherwise
// "Configuration Error". Never nil — the result is used as a key into the
// integration checker's error dictionary.
+ (NSString* _Nonnull)titleForClientError:(NSDictionary* _Nullable)clientError;

// YES when the request failed without an HTTP reply (timeout, dropped connection,
// OS-closed socket), other than a cancellation.
+ (BOOL)isNoResponseFailure:(NSHTTPURLResponse* _Nullable)response error:(NSError* _Nullable)error;

// A fresh id for one logical send, sent as request_id.
+ (NSString* _Nonnull)generateRequestId;
@end
