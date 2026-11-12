import Foundation
import XCTest
@testable import KomekHead

final class KomekPermissionTests: XCTestCase {
    private let ready = KomekPermissionState(cameraAuthorized: true, accessibilityTrusted: true, canPostEvents: true)

    func testEventPostingGrantAllowsCursorWhenAXClientCheckDisagrees() {
        let state = KomekPermissionState(cameraAuthorized: true, accessibilityTrusted: false, canPostEvents: true)
        XCTAssertTrue(state.cursorAuthorized)
        XCTAssertTrue(state.ready)
        // Preserve the disagreement for diagnostics rather than claiming an
        // AX client grant that the operating system did not report.
        XCTAssertFalse(state.accessibilityTrusted)
    }

    func testAXClientGrantCannotSubstituteForEventPostingPermission() {
        let state = KomekPermissionState(cameraAuthorized: true, accessibilityTrusted: true, canPostEvents: false)
        XCTAssertFalse(state.cursorAuthorized)
        XCTAssertFalse(state.ready)
    }

    func testCameraStillGatesTrackingEvenWithAnAuthorizedCursor() {
        let state = KomekPermissionState(cameraAuthorized: false, accessibilityTrusted: false, canPostEvents: true)
        var feedback = KomekPermissionFeedback()
        feedback.markIssue()
        XCTAssertTrue(state.cursorAuthorized)
        XCTAssertFalse(state.ready)
        XCTAssertFalse(feedback.consumeResolved(by: state))
        XCTAssertTrue(feedback.hasPendingIssue)
    }

    func testStalePermissionErrorResolvesOnceAfterBothCapabilitiesArrive() {
        var feedback = KomekPermissionFeedback()
        feedback.markIssue()
        let cameraOnly = KomekPermissionState(cameraAuthorized: true, accessibilityTrusted: true, canPostEvents: false)
        XCTAssertFalse(feedback.consumeResolved(by: cameraOnly))
        XCTAssertTrue(feedback.hasPendingIssue)

        let postingAllowed = KomekPermissionState(cameraAuthorized: true, accessibilityTrusted: false, canPostEvents: true)
        XCTAssertTrue(feedback.consumeResolved(by: postingAllowed))
        XCTAssertFalse(feedback.hasPendingIssue)
        XCTAssertFalse(feedback.consumeResolved(by: postingAllowed))
        XCTAssertFalse(feedback.consumeResolved(by: ready))
    }

    func testGrantRevokeRegrantRequiresANewPendingIssue() {
        var feedback = KomekPermissionFeedback()
        // A normal permissions refresh must not invent a resolution event.
        XCTAssertFalse(feedback.consumeResolved(by: ready))
        let revoked = KomekPermissionState(cameraAuthorized: true, accessibilityTrusted: true, canPostEvents: false)
        feedback.markIssue()
        XCTAssertFalse(feedback.consumeResolved(by: revoked))
        XCTAssertFalse(feedback.consumeResolved(by: revoked))
        XCTAssertTrue(feedback.hasPendingIssue)
        XCTAssertTrue(feedback.consumeResolved(by: ready))
        XCTAssertFalse(feedback.consumeResolved(by: ready))

        feedback.markIssue()
        XCTAssertTrue(feedback.consumeResolved(by: ready))
        XCTAssertFalse(feedback.hasPendingIssue)
    }

    func testCameraRevocationDoesNotClearAnOutstandingPermissionError() {
        var feedback = KomekPermissionFeedback()
        feedback.markIssue()
        XCTAssertTrue(feedback.consumeResolved(by: ready))
        let cameraRevoked = KomekPermissionState(cameraAuthorized: false, accessibilityTrusted: true, canPostEvents: true)
        feedback.markIssue()
        XCTAssertFalse(feedback.consumeResolved(by: cameraRevoked))
        XCTAssertTrue(feedback.hasPendingIssue)
        XCTAssertTrue(feedback.consumeResolved(by: ready))
        XCTAssertFalse(feedback.consumeResolved(by: ready))
    }

    func testDiagnosticRoundTripPreservesDistinctCapabilityResults() throws {
        let state = KomekPermissionState(cameraAuthorized: true, accessibilityTrusted: false, canPostEvents: true)
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(KomekPermissionState.self, from: data), state)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Bool])
        XCTAssertEqual(Set(fields.keys), ["cameraAuthorized", "accessibilityTrusted", "canPostEvents"])
    }
}
