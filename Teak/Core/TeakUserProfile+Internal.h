#pragma once

#import "TeakUserProfile.h"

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
