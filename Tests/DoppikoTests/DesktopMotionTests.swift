import XCTest
@testable import Doppiko

final class DesktopMotionTests: XCTestCase {
    func testEaseIsMonotoneAndPreservesExactEndpoints() {
        XCTAssertEqual(DesktopMotion.ease(-1), 0)
        XCTAssertEqual(DesktopMotion.ease(2), 1)
        let samples = (0...60).map { DesktopMotion.ease(Double($0) / 60) }
        XCTAssertEqual(samples.first, 0)
        XCTAssertEqual(samples.last, 1)
        XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { $0.0 <= $0.1 })
        XCTAssertLessThan(samples[1], 1.0 / 60)
        XCTAssertGreaterThan(samples[59], 59.0 / 60)
    }

    func testPolylineInterpolationFollowsPathRatherThanCuttingAcrossIt() {
        let path = [CGPoint.zero, CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)]
        XCTAssertEqual(DesktopMotion.point(on: path, progress: 0.25), CGPoint(x: 50, y: 0))
        XCTAssertEqual(DesktopMotion.point(on: path, progress: 0.75), CGPoint(x: 100, y: 50))
        XCTAssertEqual(DesktopMotion.point(on: path, progress: 1), path[2])
        XCTAssertEqual(DesktopMotion.length(of: path), 200)
    }

    func testTravelIsBoundedAndReducedMotionIsImmediate() {
        XCTAssertEqual(DesktopMotion.duration(distance: 0, reducedMotion: false), 0)
        XCTAssertEqual(DesktopMotion.duration(distance: 10, reducedMotion: false), 0.10)
        XCTAssertEqual(DesktopMotion.duration(distance: 10_000, reducedMotion: false), 0.26)
        XCTAssertEqual(DesktopMotion.duration(distance: 1_000, reducedMotion: true), 0)
    }

    func testEveryCursorPoseKeepsItsLeadingTipOnTheHitPoint() {
        let anchor = CGPoint(x: 8, y: 8)
        for scale: CGFloat in [0.86, 0.94, 1, 1.035] {
            for lean: CGFloat in [-0.1, 0, 0.1] {
                let transformed = CGPoint.zero.applying(DesktopMotion.cursorTransform(anchor: anchor, scale: scale, lean: lean))
                XCTAssertEqual(transformed.x, anchor.x, accuracy: 0.000001)
                XCTAssertEqual(transformed.y, anchor.y, accuracy: 0.000001)
            }
        }
    }

    func testMotionLeanCannotSpinOrAcceptInvalidCoordinates() {
        XCTAssertEqual(DesktopMotion.cursorLean(delta: CGPoint(x: 10_000, y: 5)), 0.1)
        XCTAssertEqual(DesktopMotion.cursorLean(delta: CGPoint(x: -10_000, y: 5)), -0.1)
        XCTAssertEqual(DesktopMotion.cursorLean(delta: CGPoint(x: 0, y: 50)), 0)
        XCTAssertEqual(DesktopMotion.cursorLean(delta: CGPoint(x: CGFloat.nan, y: 0)), 0)
    }
}
