import CoreGraphics
import XCTest
@testable import Doppiko

final class CompanionInteractionPolicyTests: XCTestCase {
    func testVisibleOrdinaryControlsAcceptFirstClickWhileConsentStillWaits() {
        for visibility in [CGFloat(0.03), 0.3, 0.6, 0.84] {
            XCTAssertTrue(CompanionInteractionPolicy.allowsInteraction(visibility: visibility, requiresReadableConsent: false))
            XCTAssertFalse(CompanionInteractionPolicy.allowsInteraction(visibility: visibility, requiresReadableConsent: true))
        }
    }

    func testConsentCanOnlyInteractWhenReadableAndFullyOpenStillWorks() {
        XCTAssertFalse(CompanionInteractionPolicy.allowsInteraction(visibility: 0, requiresReadableConsent: false))
        XCTAssertFalse(CompanionInteractionPolicy.allowsInteraction(visibility: .nan, requiresReadableConsent: true))
        XCTAssertTrue(CompanionInteractionPolicy.allowsInteraction(visibility: 0.85, requiresReadableConsent: true))
        XCTAssertTrue(CompanionInteractionPolicy.allowsInteraction(visibility: 1, requiresReadableConsent: true))
    }
}
