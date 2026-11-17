import AppKit
import XCTest
@testable import Doppiko

final class ScreenAnnotationTextTests: XCTestCase {
    @MainActor
    func testTextTraceUsesClampedVisibleLabelInsteadOfAnUnrelatedContour() throws {
        let view = DrawingView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        let stroke = try XCTUnwrap(view.add(.init(shape: "text", points: [CGPoint(x: 599, y: 399)], text: "Resistance 👋"), animated: false, manualProgress: true))
        XCTAssertEqual(stroke.trace.count, 2)
        let start = try XCTUnwrap(stroke.trace.first), end = try XCTUnwrap(stroke.trace.last)
        XCTAssertEqual(start.y, end.y)
        XCTAssertLessThan(start.x, end.x)
        for point in stroke.trace {
            XCTAssertTrue(view.bounds.contains(point))
        }
        // Text uses the same bounded progress driver as circles and paths.
        stroke.set(0); stroke.set(0.5); stroke.set(1)
    }

    @MainActor
    func testEmptyTextAndZeroLengthContoursAreRejectedBeforePresentation() {
        let view = DrawingView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        XCTAssertNil(view.add(.init(shape: "text", points: [.zero], text: "  "), animated: false))
        XCTAssertNil(view.add(.init(shape: "circle", points: [.zero, .zero], text: ""), animated: false))
    }
}
