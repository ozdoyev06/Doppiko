import XCTest
@testable import Doppiko

final class ToolRecoveryPolicyTests: XCTestCase {
    func testChangedApproachesAreAllowedButRepeatedFailureStops() {
        var policy = ToolRecoveryPolicy()
        XCTAssertTrue(policy.failed(tool: "desktop", arguments: ["action": "click", "x": 1]))
        XCTAssertTrue(policy.failed(tool: "desktop", arguments: ["action": "key", "keys": ["Tab"]]))
        XCTAssertTrue(policy.failed(tool: "desktop", arguments: ["x": 1, "action": "click"]))
        XCTAssertFalse(policy.failed(tool: "desktop", arguments: ["action": "click", "x": 1]))
    }
    func testActualProgressResetsTheFailureBurst() {
        var policy = ToolRecoveryPolicy()
        for value in 0..<8 { XCTAssertTrue(policy.failed(tool: "desktop", arguments: ["x": value])) }
        XCTAssertFalse(policy.failed(tool: "desktop", arguments: ["x": 9]))
        policy.succeeded()
        XCTAssertEqual(policy.failureCount, 0)
        XCTAssertTrue(policy.failed(tool: "desktop", arguments: ["x": 9]))
    }
}
