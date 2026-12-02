#import <XCTest/XCTest.h>

#import "TeakSession.h"

extern NSDictionary* TeakVersionDict;
extern NSString* const currentSessionMutex;

@interface TeakSession (BundleSetup)
+ (NSMutableArray*)whenUserIdIsReadyRunBlocks;
@end

// The AutomatedTests bundle's principal class (NSPrincipalClass in Info.plist). XCTest creates one
// instance when the bundle loads, before any test runs, so state every test needs is set up here once.
@interface TeakTestBundleSetup : NSObject <XCTestObservation>
@end

@implementation TeakTestBundleSetup

- (instancetype)init {
  self = [super init];
  if (self) {
    // Set by Teak's own init, which the test host never runs. Every TeakRequest's common payload
    // includes it, and building that payload with it nil throws.
    if (TeakVersionDict == nil) {
      TeakVersionDict = @{@"ios" : @"test"};
    }
    [[XCTestObservationCenter sharedTestObservationCenter] addTestObserver:self];
  }
  return self;
}

// A callback one test leaves waiting for identifyUser would run against whatever session a later
// test marks identified.
- (void)testCaseWillStart:(XCTestCase*)testCase {
  @synchronized(currentSessionMutex) {
    [[TeakSession whenUserIdIsReadyRunBlocks] removeAllObjects];
  }
}

@end
