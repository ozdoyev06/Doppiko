import XCTest
@testable import Doppiko

final class DesktopBatchTests: XCTestCase {
    @MainActor
    func testRejectsNestedUnknownAndOversizedGroupsBeforeExecution() async {
        let invalid: [[String: Any]] = [
            ["actions": [] as [[String: Any]]],
            ["actions": Array(repeating: ["action": "clear"], count: 9)],
            ["actions": [["action": "key", "keys": ["5"]], ["action": "batch", "actions": [["action": "clear"]]]]],
            ["actions": [["action": "key", "keys": ["5"]], ["type": "batch"]]],
            ["actions": [["action": "shell", "text": "unexpected"]]]
        ]
        for envelope in invalid {
            XCTAssertThrowsError(try DesktopController.batchActions(envelope))
        }
    }

    @MainActor
    func testEightSequentialActionsRetainOrderAndArguments() async throws {
        let sequence: [[String: Any]] = [
            ["action": "key", "keys": ["ESC"]],
            ["action": "key", "keys": ["5"]],
            ["action": "key", "keys": ["PLUS"]],
            ["action": "key", "keys": ["5"]],
            ["action": "key", "keys": ["EQUALS"]],
            ["action": "draw", "shape": "circle", "x": 10, "y": 20],
            ["action": "clear"],
            ["action": "move", "x": 100, "y": 200]
        ]
        let parsed = try DesktopController.batchActions(["actions": sequence])
        XCTAssertEqual(parsed.count, 8)
        XCTAssertEqual(parsed[2]["keys"] as? [String], ["PLUS"])
        XCTAssertEqual(parsed.last?["action"] as? String, "move")
        XCTAssertEqual(parsed.last?["x"] as? Int, 100)
    }
}
