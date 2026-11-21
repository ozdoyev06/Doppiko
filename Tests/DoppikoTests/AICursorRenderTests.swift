import CoreGraphics
import XCTest
@testable import Doppiko

final class AICursorRenderTests: XCTestCase {
    func testSuppliedGlassMarkHasTransparentMarginsAndRespondsToMotion() throws {
        let original = try XCTUnwrap(DoppikoMarker.image)
        XCTAssertGreaterThan(original.width, 250)
        func frame(_ pose: EchoPose) throws -> Data {
            let bitmap = try XCTUnwrap(CGContext(data: nil, width: 90, height: 90, bitsPerComponent: 8,
                bytesPerRow: 360, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            bitmap.translateBy(x: 8, y: 8)
            bitmap.scaleBy(x: 2, y: 2)
            DoppikoMarker.draw(in: bitmap, pose: pose)
            return try XCTUnwrap(bitmap.makeImage()?.dataProvider?.data) as Data
        }
        let idle = try frame(.init())
        XCTAssertTrue(idle.contains { $0 > 128 })
        XCTAssertNotEqual(idle, try frame(.init(offset: 1, squeeze: 1, voiceLevel: 1)))
    }

    func testVoiceAndLandingReturnToRest() {
        XCTAssertEqual(EchoPose.voice(at: 0), 0)
        XCTAssertEqual(EchoPose.voice(at: 0.135), 1, accuracy: 0.001)
        XCTAssertEqual(EchoPose.voice(at: 0.7), 0)
        XCTAssertEqual(EchoPose.voice(at: .nan), 0)
        XCTAssertEqual(EchoPose.landingPulse(at: 0.15), 1, accuracy: 0.001)
        XCTAssertEqual(EchoPose.landingPulse(at: 0.4), 0)
    }

    @MainActor
    func testCanvasNibRemainsVisibleWithSystemMouseAppearance() {
        let nib = AIPointerView(frame: .zero)
        nib.isHidden = true
        nib.showCanvasNib(at: CGPoint(x: 50, y: 40), preferences: .init(controlMode: .system),
                          drawing: true, elapsed: 1.0 / 60)
        XCTAssertFalse(nib.isHidden)
        XCTAssertEqual(nib.frame.origin, CGPoint(x: 44, y: 34))
        XCTAssertNil(nib.hitTest(CGPoint(x: 6, y: 6)))
    }

    func testVisibleGlyphStartsAtTheActualInputHotspotInEveryPose() {
        XCTAssertEqual(DesktopCursorGlyph.body.boundingBoxOfPath.minX, 0, accuracy: 0.001)
        XCTAssertEqual(DesktopCursorGlyph.body.boundingBoxOfPath.minY, 0, accuracy: 0.001)
        for anchor in [CGPoint(x: 5, y: 5), CGPoint(x: -1000, y: -400), CGPoint(x: 1439, y: 899)] {
            for size in AICursorSize.allCases {
                for scale: CGFloat in [0.88, 0.94, 1, 1.035, 1.045] {
                    for stretch: CGFloat in [0.955, 1, 1.025] {
                        for lean: CGFloat in [-0.1, 0, 0.1] {
                            var transform = DesktopCursorGlyph.transform(anchor: anchor,
                                scale: scale * size.scale, stretch: stretch, lean: lean)
                            XCTAssertEqual(CGPoint.zero.applying(transform), anchor,
                                           "A click/drag must never land beside its visible tip")
                            let bounds = DesktopCursorGlyph.body.copy(using: &transform)?.boundingBoxOfPath
                            XCTAssertNotNil(bounds)
                            XCTAssertLessThan(bounds?.width ?? .infinity, 48)
                            XCTAssertLessThan(bounds?.height ?? .infinity, 52)
                        }
                    }
                }
            }
        }
    }

    func testPresentationSettlesExactlyThenStopsRequestingIdleFrames() {
        var pose = AICursorRenderPose(scale: 0.88, stretch: 0.955, lean: 0.1,
                                     visibility: 0, captionOpacity: 0)
        let target = AICursorRenderPose(captionOpacity: 1)
        var frames = 0
        while frames < 120 {
            frames += 1
            if !pose.advance(toward: target, elapsed: 1.0 / 60) { break }
        }
        XCTAssertLessThan(frames, 40, "A static pointer must stop its animation timer")
        XCTAssertEqual(pose, target)
        XCTAssertFalse(pose.advance(toward: target, elapsed: 1.0 / 60))
    }

    func testMotionTimingIsConsistentAcrossRefreshRatesAndCannotOvershoot() {
        let target = AICursorRenderPose(scale: 0.88, stretch: 0.955, lean: -0.1,
                                        captionOpacity: 1)
        func sample(fps: Int) -> AICursorRenderPose {
            var pose = AICursorRenderPose(visibility: 0)
            for _ in 0..<fps / 5 {
                pose.advance(toward: target, elapsed: 1 / Double(fps))
                XCTAssertGreaterThanOrEqual(pose.scale, target.scale)
                XCTAssertLessThanOrEqual(pose.scale, 1)
                XCTAssertGreaterThanOrEqual(pose.lean, target.lean)
                XCTAssertLessThanOrEqual(pose.lean, 0)
                XCTAssertGreaterThanOrEqual(pose.captionOpacity, 0)
                XCTAssertLessThanOrEqual(pose.captionOpacity, 1)
            }
            return pose
        }
        let sixty = sample(fps: 60), high = sample(fps: 120)
        XCTAssertEqual(sixty.scale, high.scale, accuracy: 0.00001)
        XCTAssertEqual(sixty.stretch, high.stretch, accuracy: 0.00001)
        XCTAssertEqual(sixty.lean, high.lean, accuracy: 0.00001)
        XCTAssertEqual(sixty.visibility, high.visibility, accuracy: 0.00001)
        XCTAssertEqual(sixty.captionOpacity, high.captionOpacity, accuracy: 0.00001)
    }

    func testInvalidOrSuspendedFrameIntervalsStillProduceFiniteBoundedPoses() {
        for interval in [Double.nan, .infinity, -.infinity, -1, 0, 10_000] {
            var pose = AICursorRenderPose(visibility: 0)
            pose.advance(toward: AICursorRenderPose(scale: 0.88, stretch: 0.955, lean: 0.1), elapsed: interval)
            XCTAssertTrue(pose.scale.isFinite && pose.stretch.isFinite && pose.lean.isFinite)
            XCTAssertTrue(pose.visibility.isFinite && pose.captionOpacity.isFinite)
            XCTAssertGreaterThanOrEqual(pose.scale, 0.88)
            XCTAssertLessThanOrEqual(pose.scale, 1)
            XCTAssertGreaterThanOrEqual(pose.visibility, 0)
            XCTAssertLessThanOrEqual(pose.visibility, 1)
        }
    }
}
