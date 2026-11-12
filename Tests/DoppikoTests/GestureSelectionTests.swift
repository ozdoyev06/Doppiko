import XCTest
@testable import Doppiko

final class GestureSelectionTests: XCTestCase {
    private func circle(center: CGPoint = CGPoint(x: 17, y: 13), start: Double = 0,
                        duration: Double = 2) -> [PointerSample] {
        (0...24).map { index in
            let progress = Double(index) / 24
            let angle = progress * .pi * 2
            return PointerSample(x: center.x + cos(angle) * 9,
                                 y: center.y + sin(angle) * 8,
                                 elapsed: start + progress * duration)
        }
    }

    func testCircleSurvivesSpeakingPauseBeforeKeyRelease() throws {
        let loop = circle()
        let end = try XCTUnwrap(loop.last)
        let selection = PointerGestureSelection(samples: loop + [PointerSample(x: end.x, y: end.y, elapsed: 12)])
        let bounds = try XCTUnwrap(selection.loopBounds)
        XCTAssertEqual(bounds.midX, 17, accuracy: 2)
        XCTAssertEqual(bounds.midY, 13, accuracy: 2)
        XCTAssertEqual(selection.motionEndTime, 2)
        XCTAssertGreaterThan(selection.selectedSamples.count, 6)
    }

    func testLaterPointerTravelDoesNotReplaceCompletedCircle() throws {
        let selection = PointerGestureSelection(samples: circle() + [PointerSample(x: 800, y: 600, elapsed: 8)])
        let bounds = try XCTUnwrap(selection.loopBounds)
        XCTAssertLessThan(bounds.maxX, 30)
        XCTAssertLessThan(bounds.maxY, 25)
        XCTAssertEqual(selection.motionEndTime, 8)
        XCTAssertTrue(selection.contextSamples.contains { $0.x == 800 })
    }

    func testSlowCircleKeepsItsStartBeyondThreeSeconds() throws {
        let approach = PointerSample(x: 900, y: 600, elapsed: 0)
        let selection = PointerGestureSelection(samples: [approach] + circle(start: 1, duration: 8))
        let bounds = try XCTUnwrap(selection.loopBounds)
        let first = try XCTUnwrap(selection.selectedSamples.first)
        let last = try XCTUnwrap(selection.selectedSamples.last)
        XCTAssertEqual(bounds.midX, 17, accuracy: 2)
        XCTAssertGreaterThan(last.elapsed - first.elapsed, 3)
        XCTAssertLessThan(bounds.width, 25)
    }

    func testMostRecentCircleWinsWhenTwoTargetsWereCircled() throws {
        let selection = PointerGestureSelection(samples: circle() + circle(center: CGPoint(x: 320, y: 210), start: 5))
        let bounds = try XCTUnwrap(selection.loopBounds)
        XCTAssertEqual(bounds.midX, 320, accuracy: 2)
        XCTAssertEqual(bounds.midY, 210, accuracy: 2)
    }

    func testStraightPointingDoesNotInventLoopAndIgnoresStationaryReleaseTime() {
        let motion = (0...10).map { index in PointerSample(x: Double(index * 20), y: Double(index * 10), elapsed: Double(index)) }
        let selection = PointerGestureSelection(samples: motion + [PointerSample(x: 200, y: 100, elapsed: 22)])
        XCTAssertNil(selection.loopBounds)
        XCTAssertEqual(selection.motionEndTime, 10)
        XCTAssertEqual(selection.selectedSamples.first?.elapsed, 7)
        XCTAssertEqual(selection.selectedSamples.last?.elapsed, 10)
    }

    func testModelDescriptionRetainsCircleAfterPause() throws {
        let loop = circle()
        let end = try XCTUnwrap(loop.last)
        let snapshot = DesktopSnapshot(jpegData: Data(), width: 1280, height: 800,
                                       displayBounds: CGRect(x: 0, y: 0, width: 1280, height: 800), displayID: 1,
                                       cursor: CGPoint(x: end.x, y: end.y),
                                       trail: loop + [PointerSample(x: end.x, y: end.y, elapsed: 12)], capturedAt: Date())
        XCTAssertTrue(snapshot.gestureDescription.contains("completed CLOSED LOOP"))
        XCTAssertFalse(snapshot.gestureDescription.contains("No closed loop detected"))
    }
}
