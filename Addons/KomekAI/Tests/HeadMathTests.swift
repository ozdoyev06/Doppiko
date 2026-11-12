import XCTest
@testable import KomekHead

final class HeadMathTests: XCTestCase {
    let centered = FacePose(centerX: 0.5, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2)

    func testCalibrationNeedsThirtyStableFrames() {
        var calibration = NeutralCalibration()
        for _ in 0..<29 { XCTAssertNil(calibration.add(centered)) }
        XCTAssertEqual(calibration.progress, 29.0/30.0, accuracy: 0.001)
        XCTAssertNotNil(calibration.add(centered))
    }

    func testJitterAtNeutralDoesNotMoveCursor() {
        var motion = HeadMotionModel()
        motion.calibrate(to: centered)
        for n in 0..<25 {
            let pose = FacePose(centerX: 0.501, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2)
            XCTAssertEqual(motion.update(pose: pose, at: Double(n)/20.0, config: .init()), .zero)
        }
    }

    func testRawImageRightwardTurnMovesCursorToUsersLeft() {
        var motion = HeadMotionModel()
        motion.calibrate(to: centered)
        let turn = FacePose(centerX: 0.5, centerY: 0.5, yaw: 0.18, pitch: 0, area: 0.2)
        let movement = motion.update(pose: turn, at: 1.0, config: .init())
        XCTAssertLessThan(movement.x, 0)
    }

    func testInvertAndSpeedLimit() {
        var motion = HeadMotionModel()
        motion.calibrate(to: centered)
        let turn = FacePose(centerX: 0.8, centerY: 0.5, yaw: 0.5, pitch: 0, area: 0.2)
        var config = HeadControlConfiguration()
        config.maxSpeed = 200
        config.invertX = true
        let movement = motion.update(pose: turn, at: 1.0, config: config)
        XCTAssertGreaterThan(movement.x, 0)
        XCTAssertLessThanOrEqual(abs(movement.x), 200)
    }

    func testResetDisablesMovement() {
        var model = HeadMotionModel()
        model.calibrate(to: centered)
        model.reset()
        let p = FacePose(centerX: 0.6, centerY: 0.5, yaw: 0.2, pitch: 0, area: 0.2)
        XCTAssertEqual(model.update(pose: p, at: 1, config: .init()), .zero)
    }
}

final class TrackingSafetyTests: XCTestCase {
    private let neutral = FacePose(centerX: 0.5, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2)
    private let turned = FacePose(centerX: 0.5, centerY: 0.5, yaw: 0.2, pitch: 0, area: 0.2)

    func testMovementDuringCalibrationIsRejected() {
        var calibration = NeutralCalibration()
        for _ in 0..<29 { XCTAssertNil(calibration.add(neutral)) }
        XCTAssertNil(calibration.add(FacePose(centerX: 0.8, centerY: 0.5, yaw: 0.4, pitch: 0, area: 0.2)))
        XCTAssertEqual(calibration.progress, 0)
    }

    func testInvalidSampleBreaksConsecutiveCalibration() {
        var calibration = NeutralCalibration()
        for _ in 0..<20 { _ = calibration.add(neutral) }
        XCTAssertNil(calibration.add(FacePose(centerX: .nan, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2)))
        XCTAssertEqual(calibration.progress, 0)
        for _ in 0..<29 { XCTAssertNil(calibration.add(neutral)) }
        XCTAssertNotNil(calibration.add(neutral))
    }

    func testInvalidPoseOrConfigurationNeverProducesMovement() {
        var model = HeadMotionModel()
        model.calibrate(to: neutral)
        for area in [Double.nan, .infinity, -1, 4] {
            let invalid = FacePose(centerX: 0.5, centerY: 0.5, yaw: 0.5, pitch: 0, area: area)
            XCTAssertEqual(model.update(pose: invalid, at: 1, config: .init()), .zero)
        }
        var config = HeadControlConfiguration()
        config.sensitivity = .nan
        XCTAssertEqual(model.update(pose: turned, at: 1, config: config), .zero)
        XCTAssertEqual(model.update(pose: turned, at: .infinity, config: .init()), .zero)
        model.calibrate(to: FacePose(centerX: -1, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2))
        XCTAssertFalse(model.isCalibrated)
    }

    func testHigherSmoothingReducesSuddenVelocity() {
        var fast = HeadMotionModel()
        var smooth = HeadMotionModel()
        fast.calibrate(to: neutral)
        smooth.calibrate(to: neutral)
        var fastConfig = HeadControlConfiguration()
        var smoothConfig = HeadControlConfiguration()
        fastConfig.smoothing = 0
        smoothConfig.smoothing = 1
        _ = fast.update(pose: neutral, at: 0, config: fastConfig)
        _ = smooth.update(pose: neutral, at: 0, config: smoothConfig)
        XCTAssertLessThan(abs(smooth.update(pose: turned, at: 0.05, config: smoothConfig).x),
                          abs(fast.update(pose: turned, at: 0.05, config: fastConfig).x))
    }

    func testVerticalHeadMovementAndInversion() {
        var model = HeadMotionModel()
        model.calibrate(to: neutral)
        let up = FacePose(centerX: 0.5, centerY: 0.7, yaw: 0, pitch: 0.1, area: 0.2)
        XCTAssertLessThan(model.update(pose: up, at: 1, config: .init()).y, 0)
        model.calibrate(to: neutral)
        var inverted = HeadControlConfiguration()
        inverted.invertY = true
        XCTAssertGreaterThan(model.update(pose: up, at: 1, config: inverted).y, 0)
    }

    func testDwellClicksOnceAndRequiresLeaving() {
        var dwell = DwellClickController()
        let origin = CGPoint(x: 100, y: 100)
        XCTAssertFalse(dwell.shouldClick(at: origin, time: 0))
        XCTAssertTrue(dwell.shouldClick(at: origin, time: 1.8))
        XCTAssertFalse(dwell.shouldClick(at: origin, time: 10))
        let next = CGPoint(x: 200, y: 100)
        XCTAssertFalse(dwell.shouldClick(at: next, time: 11))
        XCTAssertTrue(dwell.shouldClick(at: next, time: 12.8))
        dwell.reset()
        XCTAssertFalse(dwell.shouldClick(at: next, time: 15))
    }
}

final class CameraCoordinateTests: XCTestCase {
    private let neutral = FacePose(centerX: 0.5, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2)

    func testUnmirroredTranslationToUsersLeftAndRight() {
        var model = HeadMotionModel()
        model.calibrate(to: neutral)
        // Facing the camera, the person's left appears on raw image-right.
        let left = FacePose(centerX: 0.65, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2)
        XCTAssertLessThan(model.update(pose: left, at: 1, config: .init()).x, 0)
        model.calibrate(to: neutral)
        let right = FacePose(centerX: 0.35, centerY: 0.5, yaw: 0, pitch: 0, area: 0.2)
        XCTAssertGreaterThan(model.update(pose: right, at: 1, config: .init()).x, 0)
    }

    func testVisionPitchDownAndImageUpHaveOppositeCursorDirections() {
        var model = HeadMotionModel()
        model.calibrate(to: neutral)
        let nodDown = FacePose(centerX: 0.5, centerY: 0.5, yaw: 0,
                               pitch: FaceImageGeometry.imagePitch(visionPitch: 0.2), area: 0.2)
        XCTAssertGreaterThan(model.update(pose: nodDown, at: 1, config: .init()).y, 0)
        model.calibrate(to: neutral)
        let moveUp = FacePose(centerX: 0.5, centerY: 0.65, yaw: 0, pitch: 0, area: 0.2)
        XCTAssertLessThan(model.update(pose: moveUp, at: 1, config: .init()).y, 0)
    }

    func testRawImageNoseDirectionProducesNaturalCursorDirection() throws {
        var left = HeadMotionModel(), right = HeadMotionModel()
        left.calibrate(to: neutral); right.calibrate(to: neutral)
        let leftSignal = try XCTUnwrap(FaceImageGeometry.horizontalSignal([CGPoint(x:0.7,y:0.5)]))
        let rightSignal = try XCTUnwrap(FaceImageGeometry.horizontalSignal([CGPoint(x:0.3,y:0.5)]))
        XCTAssertLessThan(left.update(pose:FacePose(centerX:0.5,centerY:0.5,yaw:leftSignal,pitch:0,area:0.2),at:1,config:.init()).x,0)
        XCTAssertGreaterThan(right.update(pose:FacePose(centerX:0.5,centerY:0.5,yaw:rightSignal,pitch:0,area:0.2),at:1,config:.init()).x,0)
        XCTAssertNil(FaceImageGeometry.horizontalSignal([]))
        XCTAssertNil(FaceImageGeometry.horizontalSignal([CGPoint(x:CGFloat.nan,y:0.5)]))
    }

    func testFaceLocalLandmarksAlignWithSameUnmirroredWholeImage() throws {
        let box = CGRect(x: 0.2, y: 0.25, width: 0.3, height: 0.4)
        let point = try XCTUnwrap(FaceImageGeometry.landmark(CGPoint(x: 0.2, y: 0.25), in: box))
        XCTAssertEqual(point.x, 0.26, accuracy: 0.000_001)
        XCTAssertEqual(point.y, 0.35, accuracy: 0.000_001)
        let upper = try XCTUnwrap(FaceImageGeometry.landmark(CGPoint(x: 0.2, y: 0.8), in: box))
        XCTAssertEqual(upper.x, point.x) // no unintended horizontal mirror
        XCTAssertGreaterThan(upper.y, point.y) // same lower-left image coordinates
        XCTAssertEqual(FaceImageGeometry.landmark(.zero, in: box), box.origin)
        XCTAssertEqual(FaceImageGeometry.landmark(CGPoint(x: 1, y: 1), in: box),
                       CGPoint(x: box.maxX, y: box.maxY))
    }

    func testInvalidLandmarksCannotEscapeTheFrame() {
        let box = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        XCTAssertNil(FaceImageGeometry.landmark(CGPoint(x: .nan, y: 0.5), in: box))
        XCTAssertNil(FaceImageGeometry.landmark(CGPoint(x: 1.1, y: 0.5), in: box))
        XCTAssertNil(FaceImageGeometry.landmark(CGPoint(x: 0.5, y: 0.5), in: .zero))
        XCTAssertNil(FaceImageGeometry.landmark(CGPoint(x: 1, y: 1),
                                               in: CGRect(x: 0.9, y: 0.9, width: 0.4, height: 0.4)))
    }
}

final class TrackingContinuityTests: XCTestCase {
    func testNoFaceAndMultipleFacesNeverAuthorizeMotion() {
        var gate = HeadTrackingContinuity()
        XCTAssertEqual(gate.observe(singleValidFace: true, at: 1), .valid)
        for index in 1...3 {
            XCTAssertEqual(gate.observe(singleValidFace: false, at: 1 + Double(index) / 30), .interrupted)
        }
        XCTAssertEqual(gate.observe(singleValidFace: false, at: 1.14), .resetRequired)
    }

    func testStalledCameraRequiresRecalibrationBeforeReturnedFaceCanMove() {
        var gate = HeadTrackingContinuity()
        XCTAssertEqual(gate.observe(singleValidFace: true, at: 10), .valid)
        // The timer may not have run while the UI was busy. The next sample
        // itself invalidates the old calibration after a long camera gap.
        XCTAssertEqual(gate.observe(singleValidFace: true, at: 11), .resetRequired)
        gate.reset()
        XCTAssertNil(gate.lastValidTime)
        XCTAssertEqual(gate.observe(singleValidFace: true, at: 11.03), .valid)
    }

    func testInvalidOrReversedTimeResetsContinuity() {
        var gate = HeadTrackingContinuity()
        _ = gate.observe(singleValidFace: true, at: 10)
        XCTAssertEqual(gate.observe(singleValidFace: true, at: 9), .resetRequired)
        XCTAssertEqual(gate.observe(singleValidFace: true, at: .nan), .resetRequired)
        XCTAssertNil(gate.lastValidTime)
    }

    func testIsolatedDetectionLossClearsFailureStreakWhenSingleFaceReturns() {
        var gate = HeadTrackingContinuity()
        _ = gate.observe(singleValidFace: true, at: 1)
        XCTAssertEqual(gate.observe(singleValidFace: false, at: 1.03), .interrupted)
        XCTAssertEqual(gate.observe(singleValidFace: true, at: 1.06), .valid)
        XCTAssertEqual(gate.failures, 0)
        XCTAssertEqual(gate.lastValidTime, 1.06)
    }
}

final class DisplayGeometryTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let left = CGRect(x: -1280, y: 120, width: 1280, height: 800)

    func testCursorCrossesIntoNegativeCoordinateExternalDisplay() {
        let next = CGPoint(x: -20, y: 500)
        XCTAssertEqual(HeadScreenGeometry.clamp(next, current: CGPoint(x: 5, y: 500), displays: [main, left]), next)
    }

    func testGapStaysOnCurrentDisplayAndDoesNotJumpAcrossVoid() {
        let result = HeadScreenGeometry.clamp(CGPoint(x: -10, y: 20),
                                             current: CGPoint(x: 5, y: 20), displays: [main, left])
        XCTAssertEqual(result, CGPoint(x: 1, y: 20))
        XCTAssertTrue(main.contains(result))
    }

    func testOffscreenOrInvalidDisplayListNeverInjectsUnboundedMotion() {
        let current = CGPoint(x: -1200, y: 500)
        let result = HeadScreenGeometry.clamp(CGPoint(x: -1500, y: 500), current: current, displays: [main, left])
        XCTAssertEqual(result, CGPoint(x: -1279, y: 500))
        XCTAssertEqual(HeadScreenGeometry.clamp(CGPoint(x: 100, y: 100), current: current, displays: []), current)
        XCTAssertEqual(HeadScreenGeometry.clamp(CGPoint(x: CGFloat.nan, y: 100), current: current, displays: [main]), current)
    }
}
