import CoreGraphics
import XCTest
@testable import Doppiko

final class CanvasAnimationTests: XCTestCase {
    func testLowPowerKeepsVisibleStrokeFeedbackAtThirtyFramesPerSecond() throws {
        let shape = try line(from: [20, 40], to: [800, 600])
        let timeline = CanvasAnimationTimeline(shapes: [shape], animatingFrom: 0, reducedMotion: false)
        let interval = CanvasPresentationPolicy.frameInterval(lowPower: true)
        XCTAssertEqual(interval, 1.0 / 30)
        XCTAssertGreaterThan(timeline.duration, interval)
        XCTAssertNotNil(timeline.frame(at: interval).cursorPoint)
    }

    func testStrokeTipMatchesThePaintedPrefixByDistanceRatherThanVertexCount() throws {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 90)]
        XCTAssertEqual(CanvasStrokeGeometry.prefix(points, progress: 0.5).last, CGPoint(x: 10, y: 40))
        let shape = try CanvasShape(["type": "path", "points": [[0, 0], [10, 0], [10, 90]]])
        let timeline = CanvasAnimationTimeline(shapes: [shape], animatingFrom: 0, reducedMotion: false)
        let middle = timeline.frame(at: timeline.duration / 2)
        XCTAssertEqual(middle.progress, [0.5])
        XCTAssertEqual(middle.cursorPoint, CanvasStrokeGeometry.prefix(points, progress: middle.progress[0]).last)
        XCTAssertTrue(middle.isDrawing)
    }

    func testOnlyOneNewShapeDrawsAtATimeAndPenUpTravelAddsNoInk() throws {
        let first = try line(from: [20, 40], to: [100, 40])
        let second = try line(from: [800, 600], to: [950, 600])
        let timeline = CanvasAnimationTimeline(shapes: [first, second], animatingFrom: 0, reducedMotion: false)
        var sawTravel = false
        for index in 0..<400 {
            let frame = timeline.frame(at: timeline.duration * Double(index) / 400)
            XCTAssertLessThanOrEqual(frame.progress.filter { $0 > 0 && $0 < 1 }.count, 1)
            if frame.progress[1] > 0 { XCTAssertEqual(frame.progress[0], 1) }
            if !frame.isDrawing, frame.activeShapeIndex != nil {
                sawTravel = true
                XCTAssertEqual(frame.progress, [1, 0])
                XCTAssertNotNil(frame.cursorPoint)
            }
        }
        XCTAssertTrue(sawTravel)
        let finished = timeline.frame(at: timeline.duration)
        XCTAssertEqual(finished.progress, [1, 1])
        XCTAssertNil(finished.cursorPoint)
        XCTAssertNil(finished.activeShapeIndex)
    }

    func testExistingDocumentStaysCompleteAndReducedMotionHasNoAnimatedNib() throws {
        let shapes = try (0..<48).map { _ in try line(from: [0, 0], to: [1000, 700]) }
        let added = CanvasAnimationTimeline(shapes: shapes, animatingFrom: 47, reducedMotion: false)
        XCTAssertEqual(Array(added.frame(at: 0).progress.prefix(47)), Array(repeating: 1, count: 47))
        XCTAssertEqual(added.frame(at: 0).progress.last, 0)
        let full = CanvasAnimationTimeline(shapes: shapes, animatingFrom: 0, reducedMotion: false)
        XCTAssertLessThanOrEqual(full.duration, 4.000001)
        let reduced = CanvasAnimationTimeline(shapes: shapes, animatingFrom: 0, reducedMotion: true)
        XCTAssertEqual(reduced.duration, 0)
        XCTAssertEqual(reduced.frame(at: 0).progress, Array(repeating: 1, count: 48))
        XCTAssertNil(reduced.frame(at: 0).cursorPoint)
    }

    func testCanvasLetterboxingAndQuartzMappingWorkOnOtherDisplays() throws {
        let bounds = CGRect(x: 10, y: 20, width: 500, height: 500)
        XCTAssertEqual(CanvasViewGeometry.drawingRect(in: bounds), CGRect(x: 10, y: 95, width: 500, height: 350))
        XCTAssertEqual(CanvasViewGeometry.viewPoint(for: CGPoint(x: 500, y: 350), bounds: bounds), CGPoint(x: 260, y: 270))
        XCTAssertEqual(CanvasViewGeometry.quartzPoint(fromAppKitScreen: CGPoint(x: -1200, y: 1200), mainDisplayHeight: 900),
                       CGPoint(x: -1200, y: -300))
        XCTAssertNil(CanvasViewGeometry.viewPoint(for: CGPoint(x: -1, y: 40), bounds: bounds))
        XCTAssertNil(CanvasViewGeometry.viewPoint(for: CGPoint(x: 1001, y: 40), bounds: bounds))
        XCTAssertNil(CanvasViewGeometry.viewPoint(for: CGPoint(x: CGFloat.nan, y: 40), bounds: bounds))
        XCTAssertNil(CanvasViewGeometry.viewPoint(for: .zero, bounds: .zero))
    }

    func testTextRevealsWholeGraphemesWithoutCorruptingEmojiOrAccents() {
        let text = "A👩🏽‍💻e\u{301}Z"
        XCTAssertEqual(CanvasTextProgress.visibleText(text, progress: 0), "")
        XCTAssertEqual(CanvasTextProgress.visibleText(text, progress: 0.5), "A👩🏽‍💻")
        XCTAssertEqual(CanvasTextProgress.visibleText(text, progress: 1), text)
        XCTAssertEqual(CanvasTextProgress.visibleText(text, progress: .nan), "")
    }

    private func line(from start: [Int], to end: [Int]) throws -> CanvasShape {
        try CanvasShape(["type": "path", "points": [start, end]])
    }
}
