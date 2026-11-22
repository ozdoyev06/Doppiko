import Foundation
import XCTest
@testable import Doppiko

final class ComputerUseCallTests: XCTestCase {
    func testMacModifierSpellingsAreNormalizedOnPointerAndKeyCalls() throws {
        let call = try ComputerUseCall(item:["type":"computer_call","call_id":"keys1","actions":[
            ["type":"click","x":2,"y":3,"keys":[" ⌥ "]],
            ["type":"keypress","keys":["⌘","RETURN"]]
        ]])
        XCTAssertEqual(call.nativeActions[0]["keys"] as? [String],["ALT"])
        XCTAssertEqual(call.nativeActions[1]["keys"] as? [String],["CMD","ENTER"])
    }

    private func item(_ actions: [[String: Any]], checks: [[String: Any]] = []) -> [String: Any] {
        ["type": "computer_call", "id": "cu_fixture", "call_id": "call_fixture", "status": "completed",
         "actions": actions, "pending_safety_checks": checks]
    }

    func testSingleActionAndNullableAlternativePreserveScreenshotShortcutExactlyOnce() throws {
        let key: [String: Any] = ["type": "keypress", "keys": ["Command+Control+Shift+4"]]
        var singular = item([])
        singular.removeValue(forKey: "actions")
        singular["action"] = key
        XCTAssertEqual(try ComputerUseCall(item: singular).nativeArguments?["keys"] as? [String], ["CMD", "CTRL", "SHIFT", "4"])
        singular["actions"] = NSNull()
        XCTAssertEqual(try ComputerUseCall(item: singular).nativeActions.count, 1)
        var plural = item([key]); plural["action"] = NSNull()
        XCTAssertEqual(try ComputerUseCall(item: plural).nativeActions.count, 1)
        plural["action"] = key
        XCTAssertEqual(try ComputerUseCall(item: plural).nativeActions.count, 1)
        plural["action"] = ["type": "screenshot"]
        XCTAssertThrowsError(try ComputerUseCall(item: plural))
        plural["action"] = NSNull(); plural["actions"] = "broken"
        XCTAssertThrowsError(try ComputerUseCall(item: plural))
    }

    func testPointerModifiersSurviveNativeTranslationAndRejectNonModifiers() throws {
        for action: [String: Any] in [
            ["type": "click", "x": 20, "y": 30, "keys": ["Shift"]],
            ["type": "scroll", "x": 20, "y": 30, "scroll_x": 0, "scroll_y": -100, "keys": ["Control"]],
            ["type": "drag", "path": [["x": 10, "y": 10], ["x": 20, "y": 20]], "keys": ["Option"]]
        ] {
            let call = try ComputerUseCall(item: item([action]))
            let keys = try XCTUnwrap(call.nativeArguments?["keys"] as? [String])
            XCTAssertEqual(keys.count, 1)
            XCTAssertFalse(PointerModifiers.flags(keys).isEmpty)
        }
        XCTAssertThrowsError(try PointerModifiers.parse(["SHIFT", "Shift"]))
        XCTAssertThrowsError(try PointerModifiers.parse(["A"]))
        XCTAssertEqual(PointerModifiers.flags([]).rawValue, 0)
    }

    func testClickThenTypePreservesOrderedNativeBatchWithoutClickMethodOrCodeExecution() throws {
        let call = try ComputerUseCall(item: item([
            ["type": "click", "button": "left", "x": 405, "y": 157],
            ["type": "type", "text": "penguin"]
        ]))
        XCTAssertEqual(call.callID, "call_fixture")
        XCTAssertTrue(call.hasInput)
        XCTAssertFalse(call.requestsScreenshot)
        let args = try XCTUnwrap(call.nativeArguments)
        XCTAssertEqual(args["action"] as? String, "batch")
        let leaves = try XCTUnwrap(args["actions"] as? [[String: Any]])
        XCTAssertEqual(leaves.map { $0["action"] as? String }, ["click", "type"])
        XCTAssertEqual(leaves[0]["x"] as? Int, 405)
        XCTAssertEqual(leaves[1]["text"] as? String, "penguin")
        XCTAssertNil(leaves[0]["click_method"])
        try call.validateBounds(width: 1280, height: 800)
    }

    func testCurrentActionTypesMapToTheNativeContract() throws {
        let call = try ComputerUseCall(item: item([
            ["type": "move", "x": 2, "y": 3, "keys": []],
            ["type": "double_click", "x": 4, "y": 5],
            ["type": "scroll", "x": 10, "y": 20, "scroll_x": -40, "scroll_y": 600],
            ["type": "keypress", "keys": ["Super", "ArrowLeft"]],
            ["type": "drag", "path": [["x": 5, "y": 8], ["x": 90, "y": 100]]],
            ["type": "wait"], ["type": "screenshot"]
        ]))
        XCTAssertEqual(call.nativeActions.map { $0["action"] as? String }, ["move", "double_click", "scroll", "key", "drag", "wait"])
        XCTAssertEqual(call.nativeActions[1]["button"] as? String, "left")
        XCTAssertNil(call.nativeActions[1]["click_method"], "A double click must not receive the single-click-only option")
        XCTAssertEqual(call.nativeActions[2]["delta_x"] as? Int, -40)
        XCTAssertEqual(call.nativeActions[2]["delta_y"] as? Int, 600, "The native CG boundary already inverts positive-down scroll")
        XCTAssertEqual(call.nativeActions[3]["keys"] as? [String], ["CMD", "LEFT"])
        XCTAssertNil(call.nativeActions[5]["seconds"], "Native wait has a fixed bounded duration")
        XCTAssertTrue(call.requestsScreenshot)
        XCTAssertTrue(call.hasInput)
        try call.validateBounds(width: 100, height: 101)
    }

    func testScreenshotAndWaitAreNotInputProgress() throws {
        let screenshot = try ComputerUseCall(item: item([["type": "screenshot"]]))
        XCTAssertNil(screenshot.nativeArguments)
        XCTAssertTrue(screenshot.requestsScreenshot)
        XCTAssertFalse(screenshot.hasInput)
        try screenshot.validateBounds(width: 0, height: 0)
        let wait = try ComputerUseCall(item: item([["type": "wait"], ["type": "screenshot"]]))
        XCTAssertEqual(wait.nativeArguments?["action"] as? String, "wait")
        XCTAssertFalse(wait.hasInput)
    }

    func testInvalidLaterActionsPreventConstructingAnyExecutableGroup() {
        let invalid: [[String: Any]] = [
            ["type": "click", "x": true, "y": 1],
            ["type": "move", "x": 1.5, "y": 1],
            ["type": "move", "x": Double.nan, "y": 1],
            ["type": "move", "x": -1, "y": 1],
            ["type": "click", "x": 1, "y": 1, "button": "back"],
            ["type": "click", "x": 1, "y": 1, "keys": ["A"]],
            ["type": "click", "x": 1, "y": 1, "javascript": "buy()"],
            ["type": "keypress", "keys": ["CTRL"]],
            ["type": "keypress", "keys": ["CMD", "A", "A"]],
            ["type": "keypress", "keys": ["CMD", "UNSUPPORTED"]],
            ["type": "keypress", "keys": ["A+B"]],
            ["type": "type", "text": ""],
            ["type": "type", "text": "a\u{0}b"],
            ["type": "type", "text": String(repeating: "a", count: 4001)],
            ["type": "scroll", "x": 1, "y": 1, "scroll_x": 0, "scroll_y": 0],
            ["type": "scroll", "x": 1, "y": 1, "scroll_x": 0, "scroll_y": 1201],
            ["type": "drag", "path": [["x": 1, "y": 2]]],
            ["type": "drag", "path": [["x": 1, "y": 2], ["x": 3, "y": false]]],
            ["type": "wait", "duration": 3600],
            ["type": "screenshot", "url": "https://example.com/"],
            ["type": "exec", "code": "rm -rf anything"]
        ]
        for invalidAction in invalid {
            XCTAssertThrowsError(try ComputerUseCall(item: item([
                ["type": "click", "x": 5, "y": 5], invalidAction
            ])), String(describing: invalidAction["type"]))
        }
    }

    func testEnvelopeAndSafetyChecksAreValidatedWithoutAutomaticAcknowledgement() throws {
        let check: [String: Any] = ["id": "cu_check", "code": "sensitive", "message": "Confirm the exact action"]
        let call = try ComputerUseCall(item: item([["type": "screenshot"]], checks: [check]))
        XCTAssertEqual(call.safetyChecks.first?["id"] as? String, "cu_check")
        let dataURL = "data:image/png;base64," + Data([1, 2, 3]).base64EncodedString()
        let pending = try call.makeOutput(screenshotDataURL: dataURL)
        XCTAssertNil(pending["acknowledged_safety_checks"])
        let approved = try call.makeOutput(screenshotDataURL: dataURL, acknowledgedSafetyChecks: call.safetyChecks)
        XCTAssertEqual(approved["call_id"] as? String, call.callID)
        XCTAssertEqual(approved["type"] as? String, "computer_call_output")
        let image = try XCTUnwrap(approved["output"] as? [String: Any])
        XCTAssertEqual(image["type"] as? String, "computer_screenshot")
        XCTAssertEqual(image["detail"] as? String, "original")
        XCTAssertEqual(image["image_url"] as? String, dataURL)
        XCTAssertEqual((approved["acknowledged_safety_checks"] as? [[String: Any]])?.count, 1)
        XCTAssertThrowsError(try call.makeOutput(screenshotDataURL: dataURL,
            acknowledgedSafetyChecks: [["id": "other", "code": "sensitive", "message": "Confirm the exact action"]]))
        XCTAssertThrowsError(try call.makeOutput(screenshotDataURL: dataURL,
            acknowledgedSafetyChecks: [["id": "cu_check", "code": "changed", "message": "Confirm the exact action"]]))
        XCTAssertThrowsError(try call.makeOutput(screenshotDataURL: dataURL, acknowledgedSafetyChecks: [check, check]))
        for unsafe in ["https://example.com/screenshot.png", "data:text/html;base64,SGVsbG8=", "data:image/png;base64,", "data:image/jpeg;base64,not base64"] {
            XCTAssertThrowsError(try call.makeOutput(screenshotDataURL: unsafe))
        }
        var malformed = item([["type": "screenshot"]]); malformed["status"] = "in_progress"
        XCTAssertThrowsError(try ComputerUseCall(item: malformed))
        malformed = item([["type": "screenshot"]]); malformed["call_id"] = ""
        XCTAssertThrowsError(try ComputerUseCall(item: malformed))
        malformed = item([["type": "screenshot"]]); malformed["pending_safety_checks"] = [check, check]
        XCTAssertThrowsError(try ComputerUseCall(item: malformed))
        XCTAssertThrowsError(try ComputerUseCall(item: item([["type": "screenshot"]], checks: [["id": true]])))
        XCTAssertThrowsError(try ComputerUseCall(item: item(Array(repeating: ["type": "screenshot"], count: 9))))
    }

    func testEveryCoordinateIncludingLaterDragPointsMustFitTheFreshFrame() throws {
        let call = try ComputerUseCall(item: item([
            ["type": "click", "x": 2, "y": 3],
            ["type": "drag", "path": [["x": 10, "y": 20], ["x": 100, "y": 50]]]
        ]))
        XCTAssertThrowsError(try call.validateBounds(width: 100, height: 80))
        XCTAssertThrowsError(try call.validateBounds(width: 101, height: 50))
        XCTAssertThrowsError(try call.validateBounds(width: 0, height: 80))
        try call.validateBounds(width: 101, height: 51)
    }

    func testKeyAliasesFollowMacNativeSemanticsWithoutChangingControlIntoCommand() throws {
        for (keys, expected) in [
            (["Command", "Backspace"], ["CMD", "BACKSPACE"]),
            (["Control", "A"], ["CTRL", "A"]),
            (["Alt", "Shift", "ArrowDown"], ["ALT", "SHIFT", "DOWN"]),
            ([" "], ["SPACE"]), (["Page_Up"], ["PAGEUP"]), (["Escape"], ["ESC"])
        ] {
            let call = try ComputerUseCall(item: item([["type": "keypress", "keys": keys]]))
            XCTAssertEqual(call.nativeArguments?["keys"] as? [String], expected)
        }
        let wheel = try ComputerUseCall(item: item([["type": "click", "button": "wheel", "x": 1, "y": 2]]))
        XCTAssertEqual(wheel.nativeArguments?["button"] as? String, "middle")
    }
}
