import CoreGraphics
import Foundation
import XCTest
@testable import Doppiko

final class AICursorPointTests: XCTestCase {
    func testIndicationIsFiniteRestrainedAndNeverDisplacesThePointingTip() {
        let tip = CGPoint(x: 304, y: 208)
        for time in [0.0, 0.075, 0.15, 0.225, 0.30, 1, -1, .nan, .infinity] {
            let pose = AICursorPointPolicy.pose(elapsed: time, reducedMotion: false)
            XCTAssertTrue(pose.scale.isFinite && pose.lean.isFinite)
            XCTAssertGreaterThanOrEqual(pose.scale, 1)
            XCTAssertLessThanOrEqual(pose.scale, 1.045)
            XCTAssertLessThanOrEqual(abs(pose.lean), 0.025)
            let transform = DesktopMotion.cursorTransform(anchor: tip, scale: pose.scale, lean: pose.lean)
            XCTAssertEqual(CGPoint.zero.applying(transform), tip)
        }
        XCTAssertTrue(AICursorPointPolicy.pose(elapsed: 0.15, reducedMotion: false).animating)
        XCTAssertFalse(AICursorPointPolicy.pose(elapsed: 1, reducedMotion: false).animating)
        let reduced = AICursorPointPolicy.pose(elapsed: 0.15, reducedMotion: true)
        XCTAssertEqual(reduced.scale, 1); XCTAssertEqual(reduced.lean, 0); XCTAssertFalse(reduced.animating)
    }

    func testResultLingersButAnOldExpiryCannotDismissTheNextObjectOrSpeech() {
        var lease = AICursorPointResultLease()
        let first = lease.retain(at: 10)
        XCTAssertTrue(lease.isActive(at: 10.5))
        let second = lease.retain(at: 11)
        XCTAssertFalse(lease.expire(first, at: 20))
        XCTAssertTrue(lease.isActive(at: 12))
        XCTAssertFalse(lease.expire(second, at: 12))
        XCTAssertTrue(lease.expire(second, at: 13.5))
        XCTAssertFalse(lease.isActive(at: 13.5))
        let speechReplaced = lease.retain(at: 20)
        lease.cancel()
        XCTAssertFalse(lease.expire(speechReplaced, at: 30))
    }

    @MainActor
    func testPointActionsCanExplainTwoObjectsInOrderWithinOneBatch() throws {
        let first: [String: Any] = ["action": "point", "x": 100, "y": 200, "text": "First building"]
        let second: [String: Any] = ["action": "point", "x": 450, "y": 200, "text": "Second building"]
        let actions = try DesktopController.batchActions(["action": "batch", "actions": [first, second]])
        XCTAssertEqual(actions.map { $0["text"] as? String }, ["First building", "Second building"])
        XCTAssertFalse(DesktopController.mayEditText(first))
        XCTAssertLessThanOrEqual(AICursorPointPolicy.dwellDuration, 0.4)
    }
}
