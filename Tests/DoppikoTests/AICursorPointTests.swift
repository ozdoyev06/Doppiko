import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import Doppiko

final class AICursorPointTests: XCTestCase {
    @MainActor
    func testSpokenComparisonUsesEachVisibleTargetInSequence() async throws {
        _ = NSApplication.shared
        guard !DesktopPermissions.screenLocked, NSScreen.main != nil else { throw XCTSkip("A visible Mac desktop is required") }
        let screen = DesktopSnapshot(jpegData: Data(), width: 1000, height: 800,
            displayBounds: CGDisplayBounds(CGMainDisplayID()), displayID: CGMainDisplayID(), cursor: .zero, trail: [], capturedAt: Date())
        let desktop = DesktopController()
        desktop.beginTask()
        defer { desktop.stop(restoreDesktop: false) }
        let phrases = ["notes.txt — 128 байт.", "draft.txt — 512 байт, в четыре раза больше."]
        let steps: [[String: Any]] = [
            ["action": "point", "x": 420, "y": 350, "say": phrases[0]],
            ["action": "point", "x": 420, "y": 400, "say": phrases[1]]
        ]
        var prepared: [String] = []
        var heard: [String] = []
        _ = try await desktop.perform(["action": "batch", "actions": steps], snapshot: screen, prepareNextPoint: { prepared.append($0) }) { phrase in
            XCTAssertEqual(Array(prepared.prefix(2)), phrases)
            XCTAssertTrue(desktop.hasAICursor)
            heard.append(phrase)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(heard, phrases)
        _ = try await desktop.perform(["action": "draw", "shape": "circle", "x": 420, "y": 400,
                                        "width": 60, "height": 40], snapshot: screen)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(desktop.hasActiveDrawings)
        XCTAssertTrue(desktop.hasAICursor)
    }
    @MainActor
    func testRenderedTipReachesLowerHalfOfDisplay() throws {
        _ = NSApplication.shared
        guard !DesktopPermissions.screenLocked, NSScreen.main != nil else { throw XCTSkip("A visible Mac desktop is required") }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let target = CGPoint(x: bounds.midX, y: bounds.minY + bounds.height * 0.75)
        let pointer = DesktopAIPointer()
        pointer.begin(at: CGPoint(x: bounds.minX + 50, y: bounds.minY + 50), reducedMotion: true)
        defer { pointer.end(immediate: true) }
        pointer.drive(to: target)
        let shown = try XCTUnwrap(pointer.presentedTip)
        XCTAssertEqual(shown.x, target.x, accuracy: 2)
        XCTAssertEqual(shown.y, target.y, accuracy: 2)
    }
    func testFractionalUnitCoordinatesCannotIndicateTheScreenCorner() throws {
        let shot = DesktopSnapshot(jpegData: Data(), width: 1280, height: 800,
            displayBounds: CGRect(x: -1440, y: 50, width: 1440, height: 900),
            displayID: 2, cursor: .zero, trail: [], capturedAt: Date())
        XCTAssertThrowsError(try shot.annotationPoint(x: 0.5, y: 0.75))
        XCTAssertEqual(try shot.annotationPoint(x: 640, y: 600), CGPoint(x: -720, y: 725))
        XCTAssertEqual(try shot.annotationPoint(x: 0, y: 0), CGPoint(x: -1440, y: 50))
    }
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
