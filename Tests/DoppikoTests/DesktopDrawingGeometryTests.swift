import XCTest
@testable import Doppiko

final class DesktopDrawingGeometryTests: XCTestCase {
    func testEllipseCursorAndStrokeUseAClosedContourWithExactBounds() throws {
        let trace = DesktopDrawingGeometry.trace(shape: "circle", points: [CGPoint(x:20,y:30),CGPoint(x:200,y:110)])
        let first = try XCTUnwrap(trace.first), last = try XCTUnwrap(trace.last)
        XCTAssertEqual(first, CGPoint(x:110,y:30))
        XCTAssertEqual(first,last)
        XCTAssertEqual(try XCTUnwrap(trace.map(\.x).min()),20,accuracy:0.000001)
        XCTAssertEqual(try XCTUnwrap(trace.map(\.x).max()),200,accuracy:0.000001)
        XCTAssertEqual(try XCTUnwrap(trace.map(\.y).min()),30,accuracy:0.000001)
        XCTAssertEqual(try XCTUnwrap(trace.map(\.y).max()),110,accuracy:0.000001)
    }

    func testRoundedRectangleIsClosedAndNeverLeavesItsRequestedBounds() throws {
        let trace = DesktopDrawingGeometry.trace(shape: "rect", points: [.zero,CGPoint(x:160,y:90)])
        XCTAssertEqual(trace.first,trace.last)
        XCTAssertGreaterThan(trace.count,32)
        for p in trace {
            XCTAssertGreaterThanOrEqual(p.x,-0.000001)
            XCTAssertLessThanOrEqual(p.x,160.000001)
            XCTAssertGreaterThanOrEqual(p.y,-0.000001)
            XCTAssertLessThanOrEqual(p.y,90.000001)
        }
    }

    func testFreePathPreservesEveryGivenPointAndItsFinalPosition() {
        let points = [CGPoint(x:10,y:10),CGPoint(x:70,y:80),CGPoint(x:140,y:30)]
        XCTAssertEqual(DesktopDrawingGeometry.trace(shape:"path",points:points),points)
        XCTAssertEqual(DesktopMotion.point(on:points,progress:1),points.last)
        XCTAssertTrue(DesktopDrawingGeometry.trace(shape:"circle",points:[.zero,.zero]).isEmpty)
    }

    func testDrawingDurationIsFastBoundedAndRespectsReducedMotion() {
        XCTAssertEqual(DesktopMotion.drawingDuration(distance:40,reducedMotion:false),0.18)
        XCTAssertEqual(DesktopMotion.drawingDuration(distance:10_000,reducedMotion:false),0.8)
        XCTAssertEqual(DesktopMotion.drawingDuration(distance:1_000,reducedMotion:true),0)
    }
}
