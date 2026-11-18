import CoreGraphics
import XCTest
@testable import Doppiko

final class AICursorCompanionTests: XCTestCase {
    func testBirdCompletesAnOrbitWithoutMovingTheAnchorAndStaysClearAtTheEdge() {
        let display = CGRect(x: -1000, y: 80, width: 1000, height: 750)
        let mouse = CGPoint(x: -500, y: 440)
        for size in AICursorSize.allCases {
            let scale = size.scale
            func tip(_ time: Double) -> CGPoint {
                AICursorCompanionPolicy.orbit(around: mouse, display: display, scale: scale, time: time)
            }
            XCTAssertGreaterThan(tip(0).x, mouse.x)
            XCTAssertLessThan(tip(3.2).x, mouse.x)
            XCTAssertGreaterThan(tip(1.6).y, mouse.y)
            XCTAssertLessThan(tip(4.8).y, mouse.y)
            XCTAssertEqual(tip(0), tip(6.4))
            let edge = CGPoint(x: display.minX + 3, y: display.maxY - 2)
            let resting = AICursorCompanionPolicy.target(for: edge, display: display, scale: scale)
            for t in [0.0, 1.6, 3.2, 4.8] {
                XCTAssertEqual(AICursorCompanionPolicy.orbit(around: edge, display: display, scale: scale, time: t), resting)
            }
        }
    }

    func testIdleCompanionStaysDistinctFromHardwarePointerOnEveryMonitorEdge() {
        let displays = [CGRect(x: 0, y: 0, width: 1440, height: 900),
                        CGRect(x: -1920, y: -1080, width: 1920, height: 1080)]
        for display in displays {
            for point in [CGPoint(x: display.minX + 2, y: display.minY + 2),
                          CGPoint(x: display.maxX - 2, y: display.minY + 2),
                          CGPoint(x: display.minX + 2, y: display.maxY - 2),
                          CGPoint(x: display.maxX - 2, y: display.maxY - 2),
                          CGPoint(x: display.midX, y: display.midY)] {
                for size in AICursorSize.allCases {
                    let target = AICursorCompanionPolicy.target(for: point, display: display, scale: size.scale)
                    XCTAssertTrue(display.insetBy(dx: 7, dy: 7).contains(target))
                    XCTAssertGreaterThan(hypot(target.x - point.x, target.y - point.y), 20)
                    let body = CGRect(x: target.x - 5, y: target.y - 5,
                                      width: 34 * size.scale + 10, height: 36 * size.scale + 10)
                    XCTAssertFalse(body.contains(point), "The idle companion must not cover the real pointer")
                    XCTAssertLessThanOrEqual(body.maxX, display.maxX)
                    XCTAssertLessThanOrEqual(body.maxY, display.maxY)
                }
            }
        }
    }

    func testFollowingConvergesWithoutOvershootAndStopsProducingFrames() {
        let target = CGPoint(x: 750, y: -320)
        var position = CGPoint(x: -200, y: 500)
        var previousDistance = hypot(target.x - position.x, target.y - position.y)
        var frames = 0
        while frames < 180 {
            let step = AICursorCompanionPolicy.step(from: position, toward: target, elapsed: 1.0 / 60, reducedMotion: false)
            let distance = hypot(target.x - step.position.x, target.y - step.position.y)
            XCTAssertLessThanOrEqual(distance, previousDistance)
            XCTAssertGreaterThanOrEqual(step.position.x, position.x)
            XCTAssertLessThanOrEqual(step.position.x, target.x)
            XCTAssertLessThanOrEqual(step.position.y, position.y)
            XCTAssertGreaterThanOrEqual(step.position.y, target.y)
            position = step.position; previousDistance = distance; frames += 1
            if step.settled { break }
        }
        XCTAssertEqual(position, target)
        XCTAssertLessThan(frames, 60, "No endless idle animation timer")
    }

    func testReducedMotionSnapsOnceAndNeverAnimatesCatchUp() {
        let target = CGPoint(x: 300, y: 600)
        let result = AICursorCompanionPolicy.step(from: .zero, toward: target, elapsed: 1.0 / 60, reducedMotion: true)
        XCTAssertEqual(result.position, target)
        XCTAssertTrue(result.settled)
    }

    func testMotionIsConsistentAcrossSixtyAndOneTwentyHz() {
        let target = CGPoint(x: 800, y: 600)
        func sample(fps: Double) -> CGPoint {
            var point = CGPoint.zero
            for _ in 0..<Int(fps / 5) {
                point = AICursorCompanionPolicy.step(from: point, toward: target,
                    elapsed: 1 / fps, reducedMotion: false).position
            }
            return point
        }
        let a = sample(fps: 60), b = sample(fps: 120)
        XCTAssertEqual(a.x, b.x, accuracy: 0.0001)
        XCTAssertEqual(a.y, b.y, accuracy: 0.0001)
    }

    func testActualActionAndSpeechOwnershipCannotBeDraggedAwayByHardwareMovement() {
        var state = AICursorCompanionOwnership()
        state.enabled = true
        XCTAssertTrue(state.followsHardware)
        state.actionOwned = true
        XCTAssertFalse(state.followsHardware)
        XCTAssertTrue(state.mayPresent)
        state.actionOwned = false
        XCTAssertTrue(state.followsHardware)
        state.userPointing = true
        XCTAssertFalse(state.followsHardware)
        XCTAssertFalse(state.mayPresent, "The user's selection gesture must stay unobstructed")
    }

    func testCanvasNibOwnsPresentationWithoutLeavingDesktopCompanionSuspended() {
        var state = AICursorCompanionOwnership()
        state.enabled = true
        state.canvasDrawing = true
        XCTAssertFalse(state.followsHardware)
        XCTAssertFalse(state.mayPresent)
        state.canvasDrawing = false
        XCTAssertTrue(state.followsHardware)
        XCTAssertTrue(state.mayPresent)
    }

    func testNestedCaptureAndLockSuspendBothActionAndIdlePresentation() {
        var state = AICursorCompanionOwnership()
        state.enabled = true
        state.suspensionDepth = 2
        XCTAssertFalse(state.followsHardware)
        XCTAssertFalse(state.mayPresent)
        state.suspensionDepth -= 1
        XCTAssertFalse(state.mayPresent)
        state.suspensionDepth -= 1
        XCTAssertTrue(state.followsHardware)
        state.environmentAvailable = false
        state.actionOwned = true
        XCTAssertFalse(state.mayPresent)
        XCTAssertFalse(state.followsHardware)
        state.environmentAvailable = true
        XCTAssertTrue(state.mayPresent)
        XCTAssertFalse(state.followsHardware)
    }
}
