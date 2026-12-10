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

    func testNonEditableControlValuesAndStateAreAvailableToComputerModel() {
        XCTAssertEqual(DesktopUIInspectionPolicy.semanticValue(role: "AXButton", raw: "Record screen"), "Record screen")
        XCTAssertEqual(DesktopUIInspectionPolicy.semanticValue(role: "AXCheckBox", raw: NSNumber(value: true)), "true")
        XCTAssertEqual(DesktopUIInspectionPolicy.semanticValue(role: "AXSlider", raw: NSNumber(value: 42)), "42")
        XCTAssertNil(DesktopUIInspectionPolicy.semanticValue(role: "AXTextField", raw: "private text"))
        XCTAssertNil(DesktopUIInspectionPolicy.semanticValue(role: "AXButton", raw: "sk-proj-" + String(repeating: "x", count: 40)))
        XCTAssertTrue(DesktopUIInspectionPolicy.shouldReadSelectionState(role: "AXMenuItem"))
        XCTAssertFalse(DesktopUIInspectionPolicy.shouldReadSelectionState(role: "AXStaticText"))
    }

    func testModelContextKeepsButtonSemanticsAndOmitsEditableValues() throws {
        var inspection = DesktopUIInspection(processID: 123, bundleID: "test.fixture", appName: "Fixture")
        inspection.controls = [
            DesktopUIControl(index: 0, parent: nil, role: "AXButton", title: nil,
                description: "Screen recording", help: "Stop capture", identifier: "captureToggle",
                enabled: true, selected: true, expanded: false, focused: false,
                availableActions: ["AXPress"], actionsReadComplete: true,
                bounds: DesktopUIBounds(x: 10, y: 20, width: 80, height: 30),
                globalBounds: DesktopUIBounds(x: -10, y: 20, width: 80, height: 30),
                value: nil, valueTruncated: false, semanticValue: "true"),
            DesktopUIControl(index: 1, parent: nil, role: "AXTextField", title: "Email", description: nil,
                help: nil, identifier: "email", enabled: true, selected: nil, expanded: nil, focused: true,
                availableActions: [], actionsReadComplete: true, bounds: nil, globalBounds: nil,
                value: "private editable text", valueTruncated: false, semanticValue: nil)
        ]
        let raw = try DesktopUIInspectionPolicy.encoded(inspection)
        let safe = try XCTUnwrap(DesktopUIInspectionPolicy.modelContext(from: raw))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(safe.utf8)) as? [String: Any])
        let controls = try XCTUnwrap(json["controls"] as? [[String: Any]])
        let button = try XCTUnwrap(controls.first)
        XCTAssertEqual(button["semanticValue"] as? String, "true")
        XCTAssertEqual(button["description"] as? String, "Screen recording")
        XCTAssertEqual(button["help"] as? String, "Stop capture")
        XCTAssertEqual(button["selected"] as? Bool, true)
        XCTAssertEqual(button["expanded"] as? Bool, false)
        XCTAssertEqual(button["availableActions"] as? [String], ["AXPress"])
        XCTAssertNil(button["globalBounds"])
        XCTAssertFalse(safe.contains("private editable text"))
        XCTAssertFalse(controls.contains { $0["value"] != nil })
    }

    func testClickReceiptUsesNativeAccessibleTargetInsteadOfGuessing() {
        let summary = DesktopUIInspectionPolicy.targetSummary(role: "AXButton", title: nil,
            description: "Screen capture", help: nil, identifier: "capture", value: "on",
            enabled: true, selected: true, expanded: false, actions: ["AXPress"])
        XCTAssertEqual(summary, "AXButton · \"Screen capture\" · value=\"on\" · enabled · selected · collapsed · actions=AXPress")
        XCTAssertNil(DesktopUIInspectionPolicy.targetSummary(role: "AXButton", title: nil,
            description: nil, help: nil, identifier: nil, value: nil, enabled: true,
            selected: nil, expanded: nil, actions: ["AXPress"]))
    }

    func testAccessibleTargetMatchesDifferentPixelsAndDetectsToggleState() throws {
        let before = #"{"bundleID":"fixture.app","controls":[{"role":"AXCheckBox","title":"Sync","identifier":"sync-toggle","enabled":true,"selected":false,"semanticValue":"false","availableActions":["AXPress"],"bounds":{"x":10,"y":20,"width":80,"height":30}}]}"#
        let after = #"{"bundleID":"fixture.app","controls":[{"role":"AXCheckBox","title":"Sync","identifier":"sync-toggle","enabled":true,"selected":true,"semanticValue":"true","availableActions":["AXPress"],"bounds":{"x":10,"y":20,"width":80,"height":30}}]}"#
        let firstPoint = try XCTUnwrap(DesktopUIInspectionPolicy.targetObservation(at: CGPoint(x: 12, y: 24), from: before))
        let secondPoint = try XCTUnwrap(DesktopUIInspectionPolicy.targetObservation(at: CGPoint(x: 80, y: 40), from: before))
        let updated = try XCTUnwrap(DesktopUIInspectionPolicy.targetObservation(at: CGPoint(x: 12, y: 24), from: after))
        XCTAssertEqual(firstPoint.identity, secondPoint.identity, "Different click pixels inside one control resolve to the same semantic target")
        XCTAssertTrue(firstPoint.hasMeaningfulState)
        XCTAssertTrue(firstPoint.summary.contains("AXPress"))
        XCTAssertTrue(firstPoint.summary.contains("enabled=true"))
        XCTAssertNotEqual(firstPoint.state, updated.state)
        XCTAssertTrue(DesktopUIInspectionPolicy.stateChangeSummary(from: before, to: after).contains("selected=false"))
    }

    func testFocusedTargetExposesControlNameForKeyboardActionHistory() throws {
        let context = #"{"bundleID":"fixture.app","controls":[{"role":"AXTextField","title":"Search","focused":true,"enabled":true,"bounds":{"x":10,"y":20,"width":80,"height":30}}]}"#
        let target = try XCTUnwrap(DesktopUIInspectionPolicy.focusedTargetObservation(from: context))
        XCTAssertTrue(target.summary.contains("Search"))
        XCTAssertTrue(target.summary.contains("enabled=true"))
    }

    func testUnavailableAccessibilityContextDoesNotPretendTheScreenWasUnchanged() {
        XCTAssertTrue(DesktopUIInspectionPolicy.stateChangeSummary(from: nil, to: nil).contains("inspect the screenshot"))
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
                help: nil, identifier: "field-\(index)", enabled: true, selected: nil, expanded: nil, focused: index == 0,
                availableActions: ["AXConfirm", "AXShowMenu"], actionsReadComplete: true, bounds: nil, globalBounds: nil,
                value: String(repeating: "界", count: 300), valueTruncated: true, semanticValue: nil)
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
        let safeContext = try XCTUnwrap(DesktopUIInspectionPolicy.modelContext(from: text))
        let contextJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(safeContext.utf8)) as? [String: Any])
        XCTAssertEqual(contextJSON["truncated"] as? Bool, true)
        XCTAssertEqual(contextJSON["truncationReasons"] as? [String], ["node_limit", "json_byte_limit"])
    }
}
