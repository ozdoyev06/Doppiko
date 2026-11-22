import CoreGraphics
import XCTest
@testable import Doppiko

final class GestureTrailTests: XCTestCase {
    func testGapBetweenObjectsDoesNotDrawADiagonalThroughTheDesktop() {
        var trail = GestureTrail()
        for (x,t) in [(0.0,0.0),(6,0.02),(260,0.30),(266,0.32)] {
            trail.append(point:CGPoint(x:x,y:30),at:t)
        }
        let curves = trail.chunks(at:0.33).flatMap(\.curves)
        XCTAssertFalse(curves.isEmpty)
        XCTAssertTrue(curves.allSatisfy { abs($0.end.x - $0.start.x) <= 6 })
    }

    func testInkLingersThenFadesContinuouslyAndExpires() {
        XCTAssertEqual(GestureTrail.opacity(age: 0), 1)
        XCTAssertEqual(GestureTrail.opacity(age: GestureTrail.linger), 1)
        XCTAssertEqual(GestureTrail.opacity(age: 2.625), 0.5, accuracy: 0.0000001)
        XCTAssertEqual(GestureTrail.opacity(age: GestureTrail.lifetime), 0)
        XCTAssertEqual(GestureTrail.opacity(age: 100), 0)
        let values = (0...450).map { GestureTrail.opacity(age: Double($0) / 100) }
        for pair in zip(values, values.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.0, pair.1)
            XCTAssertLessThan(pair.0 - pair.1, 0.005)
        }
        XCTAssertEqual(GestureTrail.opacity(age: .nan), 0)
        XCTAssertEqual(GestureTrail.opacity(age: .infinity), 0)
    }

    func testStationaryPollsNeverRefreshOrResurrectAStroke() {
        var trail = GestureTrail()
        XCTAssertTrue(trail.append(point: .zero, at: 0))
        XCTAssertTrue(trail.append(point: CGPoint(x: 12, y: 0), at: 0.1))
        XCTAssertFalse(trail.append(point: CGPoint(x: 12, y: 0), at: 2))
        XCTAssertEqual(trail.samples.last?.time, 0.1)
        XCTAssertFalse(trail.append(point: CGPoint(x: 12, y: 0), at: 8))
        XCTAssertTrue(trail.samples.isEmpty)
        XCTAssertTrue(trail.chunks(at: 8).isEmpty)
        XCTAssertFalse(trail.append(point: CGPoint(x: 12, y: 0), at: 9))
        XCTAssertTrue(trail.samples.isEmpty)
    }

    func testTinyMovementsAccumulateWithoutAStationaryBrightSpot() {
        var trail = GestureTrail()
        trail.append(point: .zero, at: 0)
        XCTAssertFalse(trail.append(point: CGPoint(x: 0.3, y: 0), at: 0.1))
        XCTAssertFalse(trail.append(point: CGPoint(x: 0.6, y: 0), at: 0.2))
        XCTAssertTrue(trail.append(point: CGPoint(x: 0.9, y: 0), at: 0.3))
        XCTAssertEqual(trail.samples.count, 2)
        XCTAssertEqual(trail.samples.last?.point, CGPoint(x: 0.9, y: 0))
    }

    func testExpiredTrailDoesNotConnectToTheNextStroke() throws {
        var trail = GestureTrail()
        trail.append(point: .zero, at: 0)
        trail.append(point: CGPoint(x: 20, y: 0), at: 0.1)
        XCTAssertTrue(trail.append(point: CGPoint(x: 800, y: 400), at: 10))
        XCTAssertEqual(trail.samples.count, 1)
        XCTAssertTrue(trail.chunks(at: 10).isEmpty)
        trail.append(point: CGPoint(x: 810, y: 410), at: 10.1)
        let curves = trail.chunks(at: 10.1).flatMap(\.curves)
        XCTAssertEqual(try XCTUnwrap(curves.first).start, CGPoint(x: 800, y: 400))
        XCTAssertEqual(try XCTUnwrap(curves.last).end, CGPoint(x: 810, y: 410))
    }

    func testSmoothingPreservesExactEndpointsAndContinuousMidpointJoins() throws {
        var trail = GestureTrail()
        trail.append(point: CGPoint(x: 0, y: 0), at: 0.05)
        trail.append(point: CGPoint(x: 20, y: 20), at: 0.15)
        trail.append(point: CGPoint(x: 40, y: 0), at: 0.25)
        let chunks = trail.chunks(at: 0.25)
        XCTAssertEqual(chunks.map(\.id), [0, 1, 2])
        let curves = chunks.flatMap(\.curves)
        XCTAssertEqual(curves.count, 3)
        XCTAssertEqual(try XCTUnwrap(curves.first).start, CGPoint(x: 0, y: 0))
        XCTAssertEqual(try XCTUnwrap(curves.last).end, CGPoint(x: 40, y: 0))
        XCTAssertEqual(curves[1], GestureTrailCurve(start: CGPoint(x: 10, y: 10),
                                                  control: CGPoint(x: 20, y: 20),
                                                  end: CGPoint(x: 30, y: 10)))
        for pair in zip(curves, curves.dropFirst()) { XCTAssertEqual(pair.0.end, pair.1.start) }
    }

    func testSharpCornersCannotOvershootTheirControlTriangle() {
        var trail = GestureTrail()
        let positions: [CGPoint] = [.zero, CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100), CGPoint(x: 10, y: 100)]
        for (index, point) in positions.enumerated() { trail.append(point: point, at: Double(index) * 0.1) }
        for curve in trail.chunks(at: 0.31).flatMap(\.curves) {
            let minX = min(curve.start.x, curve.control.x, curve.end.x)
            let maxX = max(curve.start.x, curve.control.x, curve.end.x)
            let minY = min(curve.start.y, curve.control.y, curve.end.y)
            let maxY = max(curve.start.y, curve.control.y, curve.end.y)
            for step in 0...20 {
                let t = CGFloat(step) / 20, s = 1 - t
                let p = CGPoint(x: s * s * curve.start.x + 2 * s * t * curve.control.x + t * t * curve.end.x,
                                y: s * s * curve.start.y + 2 * s * t * curve.control.y + t * t * curve.end.y)
                XCTAssertGreaterThanOrEqual(p.x, minX - 0.000001)
                XCTAssertLessThanOrEqual(p.x, maxX + 0.000001)
                XCTAssertGreaterThanOrEqual(p.y, minY - 0.000001)
                XCTAssertLessThanOrEqual(p.y, maxY + 0.000001)
            }
        }
    }

    func testPruningKeepsTheGeometryOfTheNewerFadingTerminalPiece() throws {
        var trail = GestureTrail()
        trail.append(point: CGPoint(x: 0, y: 0), at: 0)
        trail.append(point: CGPoint(x: 40, y: 40), at: 0.2)
        trail.append(point: CGPoint(x: 80, y: 0), at: 0.4)
        let before = try XCTUnwrap(trail.chunks(at: 0.4).last).curves
        trail.prune(at: 4.8)
        XCTAssertEqual(trail.samples.count, 1)
        XCTAssertEqual(try XCTUnwrap(trail.chunks(at: 4.8).last).curves, before)
        trail.prune(at: 5)
        XCTAssertTrue(trail.samples.isEmpty)
        XCTAssertTrue(trail.chunks(at: 5).isEmpty)
    }

    func testInvalidAndBackwardsInputDoesNotDamageTheRecordedPath() {
        var trail = GestureTrail()
        trail.append(point: .zero, at: 1)
        XCTAssertFalse(trail.append(point: .zero, at: 2))
        XCTAssertFalse(trail.append(point: CGPoint(x: 20, y: 20), at: 1.5))
        XCTAssertFalse(trail.append(point: CGPoint(x: CGFloat.infinity, y: 0), at: 3))
        XCTAssertFalse(trail.append(point: CGPoint(x: 30, y: 30), at: .nan))
        XCTAssertFalse(trail.append(point: CGPoint(x: 30, y: 30), at: .infinity))
        XCTAssertFalse(trail.append(point: CGPoint(x: 30, y: 30), at: .greatestFiniteMagnitude))
        XCTAssertTrue(trail.append(point: CGPoint(x: 20, y: 20), at: 2))
        XCTAssertEqual(trail.samples.map(\.time), [1, 2])
        trail.prune(at: .nan)
        trail.prune(at: 0)
        XCTAssertEqual(trail.samples.count, 2)
        XCTAssertTrue(trail.chunks(at: .nan).isEmpty)
    }

    func testSamplesAndLayerChunksStayBoundedDuringLongMotion() {
        var trail = GestureTrail()
        for index in 0..<2_000 {
            trail.append(point: CGPoint(x: CGFloat(index), y: CGFloat(index % 37)), at: Double(index) / 1_000)
            XCTAssertLessThanOrEqual(trail.samples.count, GestureTrail.maximumSamples)
        }
        XCTAssertEqual(trail.samples.count, GestureTrail.maximumSamples)
        XCTAssertLessThanOrEqual(trail.chunks(at: 1.999).count, 46)
        for index in 120...1_200 {
            let time = Double(index) / 60
            trail.append(point: CGPoint(x: CGFloat(index * 2), y: CGFloat(index % 37)), at: time)
            XCTAssertLessThanOrEqual(trail.samples.count, GestureTrail.maximumSamples)
            XCTAssertLessThanOrEqual(trail.chunks(at: time).count, 46)
        }
    }

    func testFutureSamplesAreNotRenderedAndClearStartsANewClock() throws {
        var trail = GestureTrail()
        trail.append(point: .zero, at: 5)
        trail.append(point: CGPoint(x: 20, y: 20), at: 6)
        XCTAssertTrue(trail.chunks(at: 4).isEmpty)
        XCTAssertTrue(trail.chunks(at: 5).isEmpty)
        XCTAssertEqual(try XCTUnwrap(trail.chunks(at: 6).last).curves.last?.end, CGPoint(x: 20, y: 20))
        trail.clear()
        XCTAssertTrue(trail.samples.isEmpty)
        XCTAssertTrue(trail.append(point: .zero, at: 0))
    }
}
