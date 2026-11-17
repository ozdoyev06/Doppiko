import XCTest
@testable import Doppiko

final class ComputerInputImagePolicyTests: XCTestCase {
    private func image(_ url: String) -> [String: Any] { ["type": "input_image", "image_url": url, "detail": "original"] }
    private func message(_ urls: [String]) -> [String: Any] {
        ["role": "user", "content": [["type": "input_text", "text": "Keep both indicated objects"]] + urls.map(image)]
    }
    private func receipt(_ url: String) -> [String: Any] {
        ["type": "computer_call_output", "call_id": "call_owned", "acknowledged_safety_checks": [["id": "approved"]],
         "output": ["type": "computer_screenshot", "image_url": url, "detail": "original"]]
    }
    func testFullScreenshotWinsOverTwoPointingCrops() throws {
        let result = try ComputerInputImagePolicy.normalized([message(["full", "crop1", "crop2"])])
        let parts = try XCTUnwrap(result[0]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.compactMap { $0["image_url"] as? String }, ["full"])
        XCTAssertEqual(parts.first?["text"] as? String, "Keep both indicated objects")
    }
    func testFreshCorrectionReplacesReceiptImageAndKeepsProtocolIdentity() throws {
        let call: [String: Any] = ["type": "computer_call", "call_id": "call_owned", "actions": [["type": "screenshot"]]]
        let input = [call, receipt("old"), message(["fresh"]), message(["historical_crop"])]
        let result = try ComputerInputImagePolicy.normalized(input, preferredImageURL: "fresh")
        XCTAssertEqual(result[0]["call_id"] as? String, "call_owned")
        XCTAssertEqual(result[1]["call_id"] as? String, "call_owned")
        XCTAssertEqual((result[1]["output"] as? [String: Any])?["image_url"] as? String, "fresh")
        XCTAssertNotNil(result[1]["acknowledged_safety_checks"])
        XCTAssertTrue(result.flatMap { $0["content"] as? [[String: Any]] ?? [] }.allSatisfy { $0["type"] as? String != "input_image" })
        XCTAssertEqual(result.count, 4, "Text context survives image normalization")
    }
    func testNoScreenshotAllowsModelToRequestOneAndPlainHistoryIsUnchanged() throws {
        let input: [[String: Any]] = [["role": "assistant", "content": "Prior result"], ["role": "user", "content": "Inspect now"]]
        let result = try ComputerInputImagePolicy.normalized(input)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0]["content"] as? String, "Prior result")
    }
    func testRepeatedNormalizationIsStableAndDoesNotRetainAnEmptyImageMessage() throws {
        let input = [receipt("old"), ["role": "user", "content": [image("new")]]]
        let first = try ComputerInputImagePolicy.normalized(input)
        let second = try ComputerInputImagePolicy.normalized(first)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: first, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: second, options: .sortedKeys))
    }
    func testMultipleReceiptsAreRejectedInsteadOfSilentlyBreakingCallIDs() {
        XCTAssertThrowsError(try ComputerInputImagePolicy.normalized([receipt("one"), receipt("two")]))
    }
}
