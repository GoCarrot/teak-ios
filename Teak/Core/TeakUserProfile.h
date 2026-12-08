#import "TeakRequest+Internal.h"

@class TeakSession;

@interface TeakUserProfile : TeakRequest

- (TeakUserProfile*)initForSession:(TeakSession*)session withDictionary:(NSDictionary*)dictionary;
- (void)setNumericAttribute:(double)value forKey:(NSString*)key;
- (void)setStringAttribute:(NSString*)value forKey:(NSString*)key;
- (void)sendHoldingBackgroundTask;
// For a profile a newer identify has replaced: drops its pending update and cancels its send, so
// neither lands after the replacement's. Later changes to it are ignored.
- (void)retire;
@end
