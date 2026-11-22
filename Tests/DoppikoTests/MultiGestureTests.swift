import CoreGraphics
import Foundation
import XCTest
@testable import Doppiko

final class MultiGestureTests: XCTestCase {
    private func circle(x: Double, y: Double, radius: Double = 24,
                        start: Double, duration: Double = 2) -> [PointerSample] {
        (0...36).map { index in
            let fraction = Double(index) / 36
            return PointerSample(x: x + cos(fraction * 2 * .pi) * radius,
                                 y: y + sin(fraction * 2 * .pi) * radius * 0.85,
                                 elapsed: start + fraction * duration)
        }
    }

    private func topCircle(x: Double, y: Double, radius: Double, start: Double) -> [PointerSample] {
        (0...40).map { index in
            let fraction = Double(index) / 40
            let angle = -.pi / 2 + fraction * .pi * 2
            return PointerSample(x: x + cos(angle) * radius, y: y + sin(angle) * radius,
                                 elapsed: start + fraction * 2)
        }
    }

    func testTwoLargeTopStartedCirclesNeverInventABridgeAcrossTheirTransition() {
        let first = topCircle(x: 400, y: 300, radius: 176, start: 0)
        let second = topCircle(x: 1072, y: 300, radius: 176, start: 3)
        let held = session(first + second)
        XCTAssertEqual(held.regions.count, 2, "Travel between completed contours is not a third indicated object")
        guard held.regions.count == 2 else { return }
        for (region, center) in zip(held.regions, [400.0, 1072.0]) {
            XCTAssertEqual(region.bounds.midX, center, accuracy: 10)
            XCTAssertEqual(region.bounds.midY, 300, accuracy: 10)
            XCTAssertLessThan(region.bounds.width, 400, "A region must not stretch across both circles")
        }
        var image = snapshot(trail: held.samples)
        image.gestureRegions = held.regions
        XCTAssertTrue(image.gestureDescription.contains("ALREADY indicated 2 distinct objects"))
        XCTAssertFalse(image.gestureDescription.contains("Object 3:"))
    }

    func testANewLargeDeliberateContourAfterAnEarlierObjectIsStillAllowed() {
        let held = session(circle(x: 110, y: 140, start: 0)
            + topCircle(x: 650, y: 500, radius: 500, start: 4))
        XCTAssertEqual(held.regions.count, 2, "The frontier must reject old bridge strokes, not new large gestures")
        guard held.regions.count == 2 else { return }
        XCTAssertEqual(held.regions[0].bounds.midX, 110, accuracy: 3)
        XCTAssertEqual(held.regions[1].bounds.midX, 650, accuracy: 20)
        XCTAssertGreaterThan(held.regions[1].bounds.width, 900)
    }

    func testTwelveIndicationsDoNotEvictTheFirstAndStationaryJitterOnlyCountsOnce() throws {
        var held = PointerGestureSession()
        for index in 0..<12 {
            let x = Double(index * 70 + 40), t = Double(index)
            XCTAssertNil(held.observeRest(.init(x: x, y: 90, elapsed: t)))
            XCTAssertNil(held.observeRest(.init(x: x + 1, y: 90, elapsed: t + 0.2)))
            XCTAssertEqual(held.observeRest(.init(x: x, y: 90, elapsed: t + 0.55))?.kind, .hover)
            XCTAssertNil(held.observeRest(.init(x: x, y: 90, elapsed: t + 0.7), click: true))
        }
        XCTAssertEqual(held.regions.count, 12)
        XCTAssertEqual(held.regions.first?.bounds.midX, 40)
        held.beginScene()
        XCTAssertTrue(held.visibleRegions.isEmpty)
        XCTAssertEqual(held.observeRest(.init(x: 40, y: 90, elapsed: 14), click: true)?.kind, .click)
        XCTAssertEqual(held.regions.count, 13)
        var loops = PointerGestureSession()
        for index in 0..<12 {
            for sample in circle(x: Double(index * 95 + 35), y: 120, start: Double(index * 4)) { loops.append(sample) }
        }
        XCTAssertEqual(loops.regions.count, 12)
        XCTAssertEqual(try XCTUnwrap(loops.regions.first).bounds.midX, 35, accuracy: 4)
    }

    func testSpeechIncludesBothContourShapesAndApproachTiming() throws {
        let held = session(twoObjects())
        var frame = snapshot(trail:held.samples)
        frame.holdPath = held.samples
        frame.gestureRegions = held.regions
        XCTAssertEqual(held.regions.count,2)
        XCTAssertGreaterThan(try XCTUnwrap(held.regions.first?.denseContour).count,24)
        let description = frame.gestureDescription
        XCTAssertTrue(description.contains("210,190@3000"))
        XCTAssertEqual(description.components(separatedBy:"Pointer contour in travel order").count-1,2)
    }

    private func twoObjects() -> [PointerSample] {
        circle(x: 110, y: 140, start: 0)
            + [PointerSample(x: 210, y: 190, elapsed: 3)]
            + circle(x: 430, y: 310, radius: 30, start: 4)
    }

    private func session(_ samples: [PointerSample]) -> PointerGestureSession {
        var result = PointerGestureSession()
        samples.forEach { result.append($0) }
        return result
    }

    private func snapshot(trail: [PointerSample], cursor: CGPoint = CGPoint(x: 700, y: 500)) -> DesktopSnapshot {
        DesktopSnapshot(jpegData: Data([0x01]), width: 1440, height: 900,
                        displayBounds: CGRect(x: -720, y: 0, width: 1440, height: 900), displayID: 1,
                        cursor: cursor, trail: trail, capturedAt: Date(timeIntervalSince1970: 0))
    }

    func testTwoDistinctCirclesKeepTheirIndicationOrderAcrossTravel() throws {
        let held = session(twoObjects())
        XCTAssertEqual(held.regions.count, 2, "A comparison needs both objects, not only the latest circle")
        guard held.regions.count == 2 else { return }
        XCTAssertEqual(held.regions[0].bounds.midX, 110, accuracy: 3)
        XCTAssertEqual(held.regions[0].bounds.midY, 140, accuracy: 3)
        XCTAssertEqual(held.regions[1].bounds.midX, 430, accuracy: 3)
        XCTAssertEqual(held.regions[1].bounds.midY, 310, accuracy: 3)
        XCTAssertLessThan(held.regions[0].endedAt, held.regions[1].startedAt)
        XCTAssertLessThan(held.regions[0].bounds.maxX, 160, "Travel between objects is not their boundary")
        XCTAssertGreaterThan(held.regions[1].bounds.minX, 380)
    }

    func testPromptNamesBothObjectsAndMapsEveryFocusToFullScreenshotCoordinates() throws {
        let held = session(twoObjects())
        var image = snapshot(trail: held.samples)
        image.gestureRegions = held.regions
        image.focusImages = [
            .init(data: Data([0x02]), region: CGRect(x: 60, y: 80, width: 150, height: 140), objectIndices: [1]),
            .init(data: Data([0x03]), region: CGRect(x: 360, y: 240, width: 180, height: 160), objectIndices: [2])
        ]
        let text = image.gestureDescription
        let first = try XCTUnwrap(text.range(of: "Object 1: CLOSED LOOP"))
        let second = try XCTUnwrap(text.range(of: "Object 2: CLOSED LOOP"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertTrue(text.contains("ALREADY indicated 2 distinct objects"))
        XCTAssertTrue(text.contains("use ALL these regions"))
        XCTAssertTrue(text.contains("fullX=60.00+normalizedZoomX*150.00"))
        XCTAssertTrue(text.contains("fullY=80.00+normalizedZoomY*140.00"))
        XCTAssertTrue(text.contains("fullX=360.00+normalizedZoomX*180.00"))
        XCTAssertTrue(text.contains("fullY=240.00+normalizedZoomY*160.00"))
        XCTAssertEqual(image.allFocusImages.map(\.objectIndices), [[1], [2]])
    }

    func testFirstObjectSurvivesThreeThousandLaterSamplesAndRawBufferEviction() throws {
        var held = session(circle(x: 110, y: 140, start: 0))
        let original = try XCTUnwrap(held.regions.first)
        for index in 0..<3_000 {
            held.append(PointerSample(x: 180 + Double(index), y: 180 + Double(index) * 0.3,
                                      elapsed: 3 + Double(index) * 0.1))
        }
        XCTAssertLessThanOrEqual(held.samples.count, PointerGestureSession.maximumSamples)
        XCTAssertGreaterThan(try XCTUnwrap(held.samples.first).elapsed, original.endedAt)
        XCTAssertEqual(held.regions.count, 1)
        XCTAssertEqual(held.regions.first, original, "Long speech and later travel must not erase the completed object")
        var image = snapshot(trail: held.samples)
        image.gestureRegions = held.regions
        XCTAssertTrue(image.gestureDescription.contains("CLOSED LOOP"), "Explicit completed regions survive even when old raw samples and the legacy loop field are absent")
        XCTAssertFalse(image.gestureDescription.contains("No closed loop detected"))
    }

    func testCirclingTheSameObjectAgainMergesAndRetainsItsFirstIndicationTime() throws {
        var held = session(circle(x: 110, y: 140, start: 0))
        let first = try XCTUnwrap(held.regions.first)
        circle(x: 111, y: 140, start: 4).forEach { held.append($0) }
        XCTAssertEqual(held.regions.count, 1, "A second pass around the same icon is not another comparison object")
        let merged = try XCTUnwrap(held.regions.first)
        XCTAssertEqual(merged.startedAt, first.startedAt)
        XCTAssertGreaterThan(merged.endedAt, first.endedAt)
        XCTAssertEqual(merged.bounds.midX, 111, accuracy: 3)
    }

    func testStraightStationaryAndInvalidSamplesNeverInventObjects() {
        var held = PointerGestureSession()
        for index in 0...80 {
            held.append(PointerSample(x: Double(index) * 4, y: Double(index) * 2, elapsed: Double(index)))
        }
        held.append(PointerSample(x: .nan, y: 160, elapsed: 81))
        held.append(PointerSample(x: 320, y: .infinity, elapsed: 82))
        held.append(PointerSample(x: 320, y: 160, elapsed: .nan))
        for index in 83...300 { held.append(PointerSample(x: 320, y: 160, elapsed: Double(index))) }
        XCTAssertTrue(held.regions.isEmpty)
        XCTAssertEqual(held.samples.count, 81)
        XCTAssertTrue(held.samples.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.elapsed.isFinite })
        XCTAssertTrue(snapshot(trail: held.samples).gestureDescription.contains("No closed loop detected"))
    }

    func testCircleThenMoveAwayKeepsTheEarlierObjectAtKeyRelease() throws {
        var held = session(circle(x: 110, y: 140, start: 0))
        let original = try XCTUnwrap(held.regions.first)
        held.append(PointerSample(x: 900, y: 700, elapsed: 12))
        held.append(PointerSample(x: 900, y: 700, elapsed: 30))
        XCTAssertEqual(held.regions, [original])
        var image = snapshot(trail: held.samples, cursor: CGPoint(x: 900, y: 700))
        image.gestureRegions = held.regions
        image.gestureLoopBounds = original.bounds
        XCTAssertTrue(image.gestureDescription.contains("Release cursor=(900,700)"))
        XCTAssertTrue(image.gestureDescription.contains("remains the indicated region"))
        XCTAssertLessThan(try XCTUnwrap(image.gestureLoopBounds).maxX, 160)
    }

    func testDenseLegacyTrailStillDescribesBothObjectsWithoutExplicitRegions() {
        let image = snapshot(trail: twoObjects())
        XCTAssertTrue(image.gestureDescription.contains("Object 1: CLOSED LOOP"))
        XCTAssertTrue(image.gestureDescription.contains("Object 2: CLOSED LOOP"))
        XCTAssertTrue(image.gestureDescription.contains("ALREADY indicated 2 distinct objects"))
    }

    func testExplicitFocusListTakesPriorityOverLegacySingleCrop() {
        var image = snapshot(trail: [])
        image.focusJPEGData = Data([0x04])
        image.focusRegion = CGRect(x: 10, y: 20, width: 30, height: 40)
        let regions = [CGRect(x: 60, y: 80, width: 150, height: 140), CGRect(x: 360, y: 240, width: 180, height: 160)]
        image.focusImages = regions.enumerated().map { .init(data: Data([UInt8($0.offset + 5)]), region: $0.element, objectIndices: [$0.offset + 1]) }
        XCTAssertEqual(image.allFocusImages.map(\.region), regions)
        XCTAssertEqual(image.allFocusImages.map(\.objectIndices), [[1], [2]])
        XCTAssertFalse(image.gestureDescription.contains("fullX=10.00+normalizedZoomX*30.00"))
    }

    func testLegacySingleFocusFallbackRequiresImageAndExactMapping() throws {
        var image = snapshot(trail: [])
        image.focusJPEGData = Data([0x07, 0x08])
        XCTAssertTrue(image.allFocusImages.isEmpty, "Bytes without a mapping cannot safely guide desktop actions")
        let region = CGRect(x: 120, y: 90, width: 240, height: 180)
        image.focusRegion = region
        let focus = try XCTUnwrap(image.allFocusImages.first)
        XCTAssertEqual(image.allFocusImages.count, 1)
        XCTAssertEqual(focus.region, region)
        XCTAssertEqual(focus.data, try XCTUnwrap(image.focusJPEGData))
        XCTAssertTrue(focus.objectIndices.isEmpty)
        XCTAssertTrue(image.gestureDescription.contains("fullX=120.00+normalizedZoomX*240.00"))
        image.focusJPEGData = nil
        XCTAssertTrue(image.allFocusImages.isEmpty)
    }
}
