import CoreGraphics
import Foundation
import XCTest
@testable import Doppiko

final class DesktopUIInspectionPolicyTests: XCTestCase {
    func testProtectedContainersAndSecureRolesOmitTheirWholeSubtree() {
        XCTAssertTrue(DesktopUIInspectionPolicy.omitSubtree(role: "AXGroup", subrole: "", protected: true))
        XCTAssertTrue(DesktopUIInspectionPolicy.omitSubtree(role: "AXTextField", subrole: "AXSecureTextField", protected: false))
        XCTAssertTrue(DesktopUIInspectionPolicy.omitSubtree(role: "AXSecureTextField", subrole: "", protected: false))
        XCTAssertFalse(DesktopUIInspectionPolicy.omitSubtree(role: "AXButton", subrole: "", protected: false, title: "Save"))
    }

    func testCredentialLabelsAreRejectedBeforeAnyTextValueIsRequested() {
        for label in ["Password", "login_password", "Passcode", "api-key", "access token", "Пароль"] {
            XCTAssertTrue(DesktopUIInspectionPolicy.omitSubtree(role: "AXTextField", subrole: "", protected: false, identifier: label), label)
        }
        XCTAssertFalse(DesktopUIInspectionPolicy.omitSubtree(role: "AXTextField", subrole: "", protected: false,
            title: "Document title", identifier: "documentTitle"))
    }

    func testOnlySmallNonsecretTextIsReturnedAndUnicodeCannotEvadeScalarBudget() throws {
        let raw = String(repeating: "a\u{0301}", count: 600)
        let value = try XCTUnwrap(DesktopUIInspectionPolicy.textValue(role: "AXTextArea", raw: raw))
        XCTAssertEqual(value.text.unicodeScalars.count, 300)
        XCTAssertTrue(value.truncated)
        XCTAssertLessThanOrEqual(value.text.utf8.count, 1_200)
        XCTAssertNil(DesktopUIInspectionPolicy.textValue(role: "AXSlider", raw: "42"))
        XCTAssertNil(DesktopUIInspectionPolicy.textValue(role: "AXTextField", raw: "sk-proj-" + String(repeating: "x", count: 40)))
        XCTAssertNil(DesktopUIInspectionPolicy.textValue(role: "AXTextField", raw: "password=do-not-expose"))
    }

    func testImageCoordinatesUseExactScreenshotScaleAndNegativeDisplayOrigin() throws {
        let frame = try XCTUnwrap(DesktopUICoordinateFrame.screenshot(width: 960, height: 600,
            displayBounds: CGRect(x: -1_440, y: -900, width: 1_440, height: 900)))
        let rect = frame.convert(DesktopUIBounds(x: -1_200, y: -600, width: 300, height: 60))
        XCTAssertEqual(frame.kind, "fullScreenshotPixels")
        XCTAssertEqual(rect.x, 160, accuracy: 0.001)
        XCTAssertEqual(rect.y, 200, accuracy: 0.001)
        XCTAssertEqual(rect.width, 200, accuracy: 0.001)
        XCTAssertEqual(rect.height, 40, accuracy: 0.001)
        let outside = frame.convert(DesktopUIBounds(x: -1_500, y: -900, width: 120, height: 60))
        XCTAssertLessThan(outside.x, 0, "Offscreen coordinates must remain explicit, rather than silently clamped to a different target")
    }

    func testNoSnapshotKeepsGlobalPointsAndInvalidFramesAreRejected() {
        let rect = DesktopUIBounds(x: -400, y: 80, width: 200, height: 40)
        XCTAssertEqual(DesktopUICoordinateFrame.global.convert(rect).x, -400)
        XCTAssertEqual(DesktopUICoordinateFrame.global.kind, "globalMacPoints")
        XCTAssertNil(DesktopUICoordinateFrame.screenshot(width: 0, height: 600,
            displayBounds: CGRect(x: 0, y: 0, width: 1_440, height: 900)))
        XCTAssertNil(DesktopUICoordinateFrame.screenshot(width: 960, height: 600, displayBounds: .zero))
    }

    func testOutputBudgetDropsWholeNodesAndRetainsExactReportedActions() throws {
        var inspection = DesktopUIInspection(processID: 123, bundleID: "test.fixture", appName: "Disposable fixture")
        inspection.controls = (0..<140).map { index in
            DesktopUIControl(index: index, parent: nil, role: "AXTextField", title: "Field \(index)", description: nil,
                identifier: "field-\(index)", enabled: true, focused: index == 0,
                availableActions: ["AXConfirm", "AXShowMenu"], actionsReadComplete: true, bounds: nil, globalBounds: nil,
                value: String(repeating: "界", count: 300), valueTruncated: true)
        }
        let text = try DesktopUIInspectionPolicy.encoded(inspection)
        XCTAssertLessThanOrEqual(text.utf8.count, 16_000)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let controls = try XCTUnwrap(json["controls"] as? [[String: Any]])
        XCTAssertLessThanOrEqual(controls.count, 120)
        XCTAssertFalse(controls.isEmpty)
        XCTAssertEqual(controls.first?["availableActions"] as? [String], ["AXConfirm", "AXShowMenu"])
        XCTAssertEqual(json["truncated"] as? Bool, true)
        XCTAssertTrue((json["reasons"] as? [String] ?? []).contains("json_byte_limit"))
        XCTAssertTrue((json["reasons"] as? [String] ?? []).contains("node_limit"))
    }
}
