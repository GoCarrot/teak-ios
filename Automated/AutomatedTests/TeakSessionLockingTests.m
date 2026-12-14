#import <XCTest/XCTest.h>

#import "AtomicPropertyAssertions.h"
#import "TeakSession.h"

// Several TeakSession properties are accessed across lock boundaries and must stay `atomic`:
//
//   - currentState / previousState are read in the currentSessionMutex lock domain (the class
//     methods) but written under @synchronized(self), so atomic keeps a cross-domain read from
//     tearing.
//   - reportDurationBlock is stored under @synchronized(self), but -reportDuration, on the
//     background queue, reads it under reportDurationMutex only to check for cancellation. atomic keeps that read
//     from retaining a pointer the store is releasing out from under it (a use-after-free seen in
//     production as an EXC_BAD_ACCESS in dispatch_block_testcancel).
//   - countryCode / userProfile / serverSessionId are reassigned in the identify-reply request
//     callback while read cross-thread by the heartbeat queue and the duration-report background
//     block. countryCode/serverSessionId have dynamic use-after-free repros in
//     RaceTripwireTests.m; userProfile has a deterministic snapshot check in
//     AtomicPropertySnapshotTests.m.
//   - launchDataOperation is reassigned in the same identify-reply callback while read from
//     several call sites, and the replaced operation frees. It has a deterministic snapshot check
//     in AtomicPropertySnapshotTests.m.
//
// A behavioral race test for currentState/previousState/reportDurationBlock isn't feasible — on
// ARM64 aligned pointer reads don't actually tear, so the race is formal (UB / TSan-detectable)
// rather than observable — and these tests instead pin the declarations to atomic via the
// Objective-C runtime, failing if any reverts. countryCode/userProfile/serverSessionId/
// launchDataOperation get the same static pin as a cheap permanent guard, on top of those
// behavioral tests.
@interface TeakSessionLockingTests : XCTestCase
@end

@implementation TeakSessionLockingTests

- (void)testCurrentStateIsAtomic {
  XCTAssertTrue(isAtomicProperty([TeakSession class], "currentState"),
                 @"TeakSession.currentState must stay atomic — read under currentSessionMutex, written under @synchronized(self)");
}

- (void)testPreviousStateIsAtomic {
  XCTAssertTrue(isAtomicProperty([TeakSession class], "previousState"),
                 @"TeakSession.previousState must stay atomic — same cross-lock-domain access as currentState");
}

- (void)testReportDurationBlockIsAtomic {
  XCTAssertTrue(isAtomicProperty([TeakSession class], "reportDurationBlock"),
                 @"TeakSession.reportDurationBlock must stay atomic — it's stored under @synchronized(self) while the background-queue body reads it under reportDurationMutex only");
}

- (void)testCountryCodeIsAtomic {
  XCTAssertTrue(isAtomicProperty([TeakSession class], "countryCode"),
                 @"TeakSession.countryCode must stay atomic — reassigned in the identify-reply callback while sendHeartbeat reads it on the heartbeat queue");
}

- (void)testUserProfileIsAtomic {
  XCTAssertTrue(isAtomicProperty([TeakSession class], "userProfile"),
                 @"TeakSession.userProfile must stay atomic — reassigned in the identify-reply callback while read and sent on the operation queue");
}

- (void)testServerSessionIdIsAtomic {
  XCTAssertTrue(isAtomicProperty([TeakSession class], "serverSessionId"),
                 @"TeakSession.serverSessionId must stay atomic — reassigned in the identify-reply callback while read by the duration-report background block");
}

- (void)testLaunchDataOperationIsAtomic {
  XCTAssertTrue(isAtomicProperty([TeakSession class], "launchDataOperation"),
                 @"TeakSession.launchDataOperation must stay atomic — reassigned in the identify-reply callback while read from sendUserIdentifier, identifyUserOperation, and processAttributionAndDispatchEvents");
}

@end
