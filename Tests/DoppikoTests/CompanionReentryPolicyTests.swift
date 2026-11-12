import XCTest
@testable import Doppiko

final class CompanionReentryPolicyTests: XCTestCase {
    func testPointerAlreadyRestingAtTopMustLeaveAndReenterAfterCapture() {
        var policy = CompanionHoverReentryPolicy()
        policy.begin(pointerInside: true)
        XCTAssertFalse(policy.consume(pointerInside: true))
        XCTAssertFalse(policy.consume(pointerInside: true), "A held pointer is not a new open request")
        XCTAssertFalse(policy.consume(pointerInside: false))
        XCTAssertTrue(policy.consume(pointerInside: true))
        XCTAssertFalse(policy.isSuppressed)
    }

    func testPointerOutsideAtCaptureCanOpenOnItsFirstRealEntry() {
        var policy = CompanionHoverReentryPolicy()
        policy.begin(pointerInside: false)
        XCTAssertFalse(policy.consume(pointerInside: false))
        XCTAssertTrue(policy.consume(pointerInside: true))
        XCTAssertFalse(policy.consume(pointerInside: true), "One entry is consumed only once")
    }

    func testRepeatedCaptureDoesNotForgetAnExitObservedBetweenRounds() {
        var policy = CompanionHoverReentryPolicy()
        policy.begin(pointerInside: true)
        XCTAssertFalse(policy.consume(pointerInside: false))
        policy.begin(pointerInside: true) // Entry occurred during the next synchronous capture.
        XCTAssertTrue(policy.consume(pointerInside: true))
    }

    func testASeparateLaterSuppressionRequiresAnotherFreshExitAndEntry() {
        var policy = CompanionHoverReentryPolicy()
        policy.begin(pointerInside: false)
        XCTAssertTrue(policy.consume(pointerInside: true))
        policy.begin(pointerInside: true)
        XCTAssertFalse(policy.consume(pointerInside: true))
        XCTAssertFalse(policy.consume(pointerInside: false))
        XCTAssertTrue(policy.consume(pointerInside: true))
    }

    func testExplicitInterfacePresentationClearsOnlyTheSuppressionGate() {
        var policy = CompanionHoverReentryPolicy()
        policy.begin(pointerInside: true)
        policy.reset()
        XCTAssertFalse(policy.isSuppressed)
        XCTAssertFalse(policy.consume(pointerInside: false))
        XCTAssertFalse(policy.consume(pointerInside: true), "Normal visible hover, not the hidden override, now owns opening")
    }
}
