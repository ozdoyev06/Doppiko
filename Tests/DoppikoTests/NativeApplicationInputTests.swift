import CoreGraphics
import XCTest
@testable import Doppiko

final class NativeApplicationInputTests: XCTestCase {
    func testExplicitMethodCanBeChosenAfterInspectionWithoutChangingTheDefault() throws {
        XCTAssertEqual(try NativeApplicationInputPolicy.clickMethod(nil, action: "click"), .automatic)
        XCTAssertEqual(try NativeApplicationInputPolicy.clickMethod("auto", action: "click"), .automatic)
        XCTAssertEqual(try NativeApplicationInputPolicy.clickMethod("application", action: "click"), .application)
        XCTAssertEqual(try NativeApplicationInputPolicy.clickMethod(NSNull(), action: "click"), .automatic)
        XCTAssertEqual(try NativeApplicationInputPolicy.clickMethod(" Application ", action: "click"), .application)
        XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .failed(-25204), button: .left, count: 1),
                       "An explicit later choice must not weaken automatic timeout handling")
    }

    func testMalformedClickMethodsAreRejectedAndIrrelevantFieldsIgnored() throws {
        let invalid: [Any] = ["system", true, 1, ["application"]]
        for value in invalid {
            XCTAssertThrowsError(try NativeApplicationInputPolicy.clickMethod(value, action: "click"))
        }
        for action in ["type", "move", "drag", "double_click", "batch"] {
            XCTAssertEqual(try NativeApplicationInputPolicy.clickMethod("application", action: action), .automatic)
            XCTAssertEqual(try NativeApplicationInputPolicy.clickMethod(nil, action: action), .automatic)
        }
    }

    func testOnlyDeterministicallyUnsupportedClicksQualify() {
        XCTAssertTrue(NativeApplicationInputPolicy.allowsFallback(after: .unsupported("No AXPress"), button: .left, count: 1))
        XCTAssertTrue(NativeApplicationInputPolicy.allowsFallback(after: .failed(-25206), button: .right, count: 1))
        for code: Int32 in [-25204, -25200, -25202, -25211, -25208] {
            XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .failed(code), button: .left, count: 1))
        }
        XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .unavailable("protected"), button: .left, count: 1))
        XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .unsupported("double"), button: .left, count: 2))
        XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .unsupported("middle"), button: .center, count: 1))
    }

    func testReadFailureDoesNotHaveMutationTimeoutSemantics() {
        for code: Int32 in [-25200, -25204, -25208, -25212] {
            XCTAssertTrue(NativeApplicationInputPolicy.allowsFallback(after: .readUnavailable(code), button: .left, count: 1))
            XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .failed(code), button: .left, count: 1))
        }
        XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .readUnavailable(-25211), button: .left, count: 1))
        XCTAssertFalse(NativeApplicationInputPolicy.allowsFallback(after: .readUnavailable(-25201), button: .left, count: 1))
    }

    func testKnownProtectedDisabledAndSecurityApplicationsAreBlocked() {
        XCTAssertFalse(NativeApplicationInputPolicy.targetPermitsInput(role: "AXSecureTextField", subrole: "", protected: false, enabled: true))
        XCTAssertFalse(NativeApplicationInputPolicy.targetPermitsInput(role: "AXTextField", subrole: "AXSecureTextField", protected: false, enabled: true))
        XCTAssertFalse(NativeApplicationInputPolicy.targetPermitsInput(role: "AXGroup", subrole: "", protected: true, enabled: true))
        XCTAssertFalse(NativeApplicationInputPolicy.targetPermitsInput(role: "AXButton", subrole: "", protected: false, enabled: false))
        XCTAssertTrue(NativeApplicationInputPolicy.targetPermitsInput(role: "AXGroup", subrole: "", protected: false, enabled: true))
        XCTAssertFalse(NativeApplicationInputPolicy.applicationPermitsInput(bundleID: "com.apple.SecurityAgent", name: nil))
        XCTAssertFalse(NativeApplicationInputPolicy.applicationPermitsInput(bundleID: nil, name: "loginwindow"))
        XCTAssertTrue(NativeApplicationInputPolicy.applicationPermitsInput(bundleID: "ru.keepcoder.Telegram", name: "Telegram"))
    }

    func testPublicFactoryCoordinatesMatchRealOwnedReceiverProof() throws {
        let window = CGRect(x: 430, y: 300, width: 580, height: 282)
        let point = CGPoint(x: 575, y: 428)
        let location = try XCTUnwrap(NativeApplicationInputPolicy.eventLocation(global: point, window: window, mainDisplayHeight: 900))
        XCTAssertEqual(location, CGPoint(x: 145, y: 772))
        // Factory screen flip gives local Quartz y128. Receiver flips using
        // its own282pt window, yielding verified NSButton base y154.
        XCTAssertEqual(window.height - (900 - location.y), 154)
    }

    func testCoordinatesWorkOnDisplaysAboveAndLeftWithoutUsingRetinaPixels() throws {
        let window = CGRect(x: -800, y: -500, width: 600, height: 400)
        let location = try XCTUnwrap(NativeApplicationInputPolicy.eventLocation(global: CGPoint(x: -700, y: -450), window: window, mainDisplayHeight: 900))
        XCTAssertEqual(location, CGPoint(x: 100, y: 850))
        XCTAssertEqual(window.height - (900 - location.y), 350)
    }

    func testMalformedAndOffWindowCoordinatesAreRejected() {
        let window = CGRect(x: 10, y: 20, width: 100, height: 90)
        for p in [CGPoint(x: CGFloat.infinity, y: 30), CGPoint(x: 9, y: 30), CGPoint(x: 110, y: 30)] {
            XCTAssertNil(NativeApplicationInputPolicy.eventLocation(global: p, window: window, mainDisplayHeight: 900))
        }
        XCTAssertNil(NativeApplicationInputPolicy.eventLocation(global: CGPoint(x: 20, y: 30), window: window, mainDisplayHeight: .nan))
    }

    func testHiddenForeignAndFullyTransparentWindowsCannotBecomeTargets() throws {
        let bounds = CGRect(x: 10, y: 20, width: 100, height: 90)
        let candidates = [
            NativeApplicationWindow(id: 2, processID: 30, bounds: bounds, visible: false, alpha: 1),
            NativeApplicationWindow(id: 3, processID: 30, bounds: bounds, visible: true, alpha: 0),
            NativeApplicationWindow(id: 4, processID: 30, bounds: bounds, visible: true, alpha: 1)
        ]
        XCTAssertEqual(NativeApplicationInputPolicy.targetWindow(in: candidates, processID: 30, point: CGPoint(x: 20, y: 30))?.id, 4)
    }

    func testNativeFallbackNeverClicksThroughAnotherApplicationsWindow() {
        let bounds = CGRect(x: 10, y: 20, width: 100, height: 90)
        let front = NativeApplicationWindow(id: 1, processID: 20, bounds: bounds, visible: true, alpha: 1)
        let back = NativeApplicationWindow(id: 2, processID: 30, bounds: bounds, visible: true, alpha: 1)
        XCTAssertNil(NativeApplicationInputPolicy.targetWindow(in: [front, back], processID: 30, point: CGPoint(x: 20, y: 30)))
        XCTAssertEqual(NativeApplicationInputPolicy.targetWindow(in: [front, back], processID: 30,
            point: CGPoint(x: 20, y: 30), transparentForeignWindowIDs: [1])?.id, 2)
        XCTAssertNil(NativeApplicationInputPolicy.targetWindow(in: [front, back], processID: 30,
            point: CGPoint(x: 20, y: 30), transparentForeignWindowIDs: [99]))
    }

    func testTransparentForeignPixelsRequireCompleteReadableProof() {
        let clear = [UInt8](repeating: 0, count: 36)
        XCTAssertTrue(NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: 1, screenGranted: true, sourceHasAlpha: true, rgba: clear))
        var oneVisible = clear; oneVisible[19] = 1
        XCTAssertFalse(NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: 1, screenGranted: true, sourceHasAlpha: true, rgba: oneVisible))
        XCTAssertFalse(NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: 0, screenGranted: true, sourceHasAlpha: true, rgba: clear))
        XCTAssertFalse(NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: nil, screenGranted: true, sourceHasAlpha: true, rgba: clear))
        XCTAssertFalse(NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: 1, screenGranted: false, sourceHasAlpha: true, rgba: clear))
        XCTAssertFalse(NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: 1, screenGranted: true, sourceHasAlpha: false, rgba: clear))
        XCTAssertFalse(NativeApplicationInputPolicy.transparentPatchIsProven(sharingState: 1, screenGranted: true, sourceHasAlpha: true, rgba: []))
    }

    func testAChangedWindowFocusOrAXOwnerCancelsBeforeDown() {
        let point = CGPoint(x: 20, y: 30)
        let target = NativeApplicationWindow(id: 4, processID: 30, bounds: CGRect(x: 10, y: 20, width: 100, height: 90), visible: true, alpha: 1)
        XCTAssertTrue(NativeApplicationInputPolicy.targetStillMatches(target, windows: [target], frontmostPID: 30, hitPID: 30, point: point))
        XCTAssertFalse(NativeApplicationInputPolicy.targetStillMatches(target, windows: [target], frontmostPID: 31, hitPID: 30, point: point))
        XCTAssertFalse(NativeApplicationInputPolicy.targetStillMatches(target, windows: [target], frontmostPID: 30, hitPID: 31, point: point))
        let replaced = NativeApplicationWindow(id: 5, processID: 30, bounds: target.bounds, visible: true, alpha: 1)
        XCTAssertFalse(NativeApplicationInputPolicy.targetStillMatches(target, windows: [replaced], frontmostPID: 30, hitPID: 30, point: point))
        let moved = NativeApplicationWindow(id: 4, processID: 30, bounds: target.bounds.offsetBy(dx: 3, dy: 0), visible: true, alpha: 1)
        XCTAssertFalse(NativeApplicationInputPolicy.targetStillMatches(target, windows: [moved], frontmostPID: 30, hitPID: 30, point: point))
    }
}
