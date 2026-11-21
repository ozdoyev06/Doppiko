import CoreGraphics
import XCTest
@testable import Doppiko

final class AICursorRenderTests: XCTestCase {
    func testSmallMarkerPaintsTheContactPointAndLeavesSpaceBeforeTheTab() throws {
        // Use Retina pixels so a one-point contact on the small preset is testable.
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 80, height: 80, bitsPerComponent: 8,
            bytesPerRow: 320, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.translateBy(x: 12, y: 14)
        let scale = 2 * AICursorSize.small.scale
        bitmap.scaleBy(x: scale, y: scale)
        DoppikoMarker.draw(in: bitmap)
        let image = try XCTUnwrap(bitmap.makeImage())
        let bytes = try XCTUnwrap(image.dataProvider?.data)
        let pixels = try XCTUnwrap(CFDataGetBytePtr(bytes))
        func pixel(_ x: Int, _ y: Int) -> (red: UInt8, blue: UInt8, alpha: UInt8) {
            let i = (image.height - y - 1) * image.bytesPerRow + x * 4
            return (pixels[i], pixels[i + 2], pixels[i + 3])
        }
        let contact = pixel(12, 14), tab = pixel(35, 25)
        XCTAssertGreaterThan(contact.alpha, 240)
        XCTAssertGreaterThan(Int(contact.red) - Int(contact.blue), 80)
        XCTAssertGreaterThan(Int(tab.red) - Int(tab.blue), 80)
        XCTAssertLessThan(pixel(16, 16).alpha, 20)
    }

    func testSwiftletFoldsItsWingAndOpensItsBillAroundAFixedContact() {
        let rest = DoppikoMarker.paths(for: .init())
        let flying = DoppikoMarker.paths(for: .init(wing: 1))
        let pressed = DoppikoMarker.paths(for: .init(wing: -1, blink: 1))
        let speaking = DoppikoMarker.paths(for: .init(beak: 1))
        XCTAssertLessThan(flying.body.boundingBoxOfPath.minY, rest.body.boundingBoxOfPath.minY)
        XCTAssertLessThan(pressed.eye.boundingBoxOfPath.height, rest.eye.boundingBoxOfPath.height)
        XCTAssertNotEqual(speaking.body, rest.body)
        XCTAssertEqual(speaking.feather, rest.feather)
        for body in [rest.body, flying.body, pressed.body, speaking.body] {
            XCTAssertGreaterThan(body.boundingBoxOfPath.minX, DoppikoMarker.contact.boundingBoxOfPath.maxX)
        }
    }

    func testSwiftletPhrasingAndBlinkReturnToRest() {
        XCTAssertEqual(SwiftletPose.voice(at: 0), 0)
        XCTAssertEqual(SwiftletPose.voice(at: 0.135), 1, accuracy: 0.001)
        XCTAssertEqual(SwiftletPose.voice(at: 0.7), 0)
        XCTAssertEqual(SwiftletPose.voice(at: .nan), 0)
        XCTAssertEqual(SwiftletPose.landingBlink(at: 0.15), 1, accuracy: 0.001)
        XCTAssertEqual(SwiftletPose.landingBlink(at: 0.4), 0)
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
