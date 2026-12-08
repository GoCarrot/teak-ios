#import "TeakRequest+Internal.h"

@class TeakSession;

@interface TeakUserProfile : TeakRequest

- (TeakUserProfile*)initForSession:(TeakSession*)session withDictionary:(NSDictionary*)dictionary;
- (void)setNumericAttribute:(double)value forKey:(NSString*)key;
- (void)setStringAttribute:(NSString*)value forKey:(NSString*)key;
- (void)sendHoldingBackgroundTask;
// For a profile a newer identify has replaced: sends its pending update now and makes that send,
// or the one still out, `replacement`'s, so `replacement`'s first send cancels it. Later changes to
// this profile are ignored.
- (void)handOffTo:(TeakUserProfile*)replacement;
@end
