import Foundation
import XCTest
@testable import Doppiko

final class AIResponseDecoderTests: XCTestCase {
    private func functionCall(arguments: String = "{\"action\":\"draw\",\"shape\":\"path\",\"points\":[{\"x\":1,\"y\":2},{\"x\":3,\"y\":4}]}") -> [String: Any] {
        ["type": "function_call", "status": "completed", "name": "desktop_action", "call_id": "call_test", "arguments": arguments]
    }

    private func envelope(status: String = "completed", output: [[String: Any]]) -> [String: Any] {
        ["id": "response_test", "status": status, "output": output,
         "usage": ["input_tokens": 100, "output_tokens": 400, "output_tokens_details": ["reasoning_tokens": 77]]]
    }

    func testCompletedToolCallPreservesFullArgumentsAndUsage() throws {
        let reply = try AIResponseDecoder.decode(envelope(output: [functionCall()]))
        XCTAssertEqual(reply.calls.count, 1)
        XCTAssertEqual(reply.calls.first?.name, "desktop_action")
        XCTAssertEqual(reply.calls.first?.arguments["action"] as? String, "draw")
        XCTAssertEqual((reply.calls.first?.arguments["points"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(reply.usage.outputTokens, 400)
        XCTAssertEqual(reply.responseID, "response_test")
    }

    func testEquivalentJSONEncodingsAreNormalizedOnceAndPreserveCallOrderAndIDsForContinuation() throws {
        let object = ["action": "type", "text": "{literal} \"Привет\""]
        let normal = try JSONEncoder().encode(object)
        let quoted = try JSONEncoder().encode(String(decoding: normal, as: UTF8.self))
        for arguments: Any in [object, String(decoding: quoted, as: UTF8.self)] {
            var call = functionCall(); call["arguments"] = arguments
            let json = envelope(output: [["type": "reasoning", "id": "r"], call])
            let result = try AIResponseDecoder.decode(json)
            XCTAssertEqual(result.calls.first?.arguments as? [String: String], object)
            XCTAssertEqual(result.continuationItems.compactMap { $0["type"] as? String }, ["reasoning", "function_call"])
            let canonical = try XCTUnwrap(result.continuationItems.last?["arguments"] as? String)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(canonical.utf8)), object)
            XCTAssertEqual(result.continuationItems.last?["call_id"] as? String, "call_test")
            XCTAssertFalse(AIResponseMetadata(json: json).invalidToolJSON)
        }
    }

    func testOutputLimitRejectsEvenAValidEarlierCallAndDiagnosesTruncatedJSON() {
        let broken = functionCall(arguments: "{\"action\":\"draw\",\"points\":[")
        var json = envelope(status: "incomplete", output: [functionCall(), broken])
        json["incomplete_details"] = ["reason": "max_output_tokens"]
        XCTAssertThrowsError(try AIResponseDecoder.decode(json)) { error in
            switch error {
            case OpenAIError.responseOutputLimit: break
            default: XCTFail("Expected a token-limit failure, received \(type(of: error))")
            }
        }
        let metadata = AIResponseMetadata(json: json)
        XCTAssertEqual(metadata.status, "incomplete")
        XCTAssertEqual(metadata.incompleteReason, "max_output_tokens")
        XCTAssertTrue(metadata.invalidToolJSON)
        XCTAssertTrue(metadata.truncatedToolJSON)
        XCTAssertEqual(metadata.reasoningTokens, 77)
    }

    func testMalformedCompletedArgumentsRejectWholeReplyWithoutRawJSONError() {
        for args in ["{\"action\":", "[]", "\"not an object\""] {
            let json = envelope(output: [functionCall(), functionCall(arguments: args)])
            XCTAssertThrowsError(try AIResponseDecoder.decode(json)) { error in
                switch error {
                case OpenAIError.invalidToolArguments: break
                default: XCTFail("Expected safe tool-argument failure, received \(type(of: error))")
                }
            }
            XCTAssertFalse(AIResponseMetadata(json: json).truncatedToolJSON)
        }
    }

    func testIncompleteItemCannotEscapeInsideCompletedEnvelope() {
        var call = functionCall()
        call["status"] = "in_progress"
        XCTAssertThrowsError(try AIResponseDecoder.decode(envelope(output: [call]))) { error in
            switch error {
            case OpenAIError.responseIncomplete: break
            default: XCTFail("Expected incomplete item failure")
            }
        }
    }

    func testFilteredAndFailedResponsesHaveDistinctErrors() {
        var filtered = envelope(status: "incomplete", output: [])
        filtered["incomplete_details"] = ["reason": "content_filter"]
        XCTAssertThrowsError(try AIResponseDecoder.decode(filtered)) { error in
            switch error {
            case OpenAIError.responseFiltered: break
            default: XCTFail("Expected content-filter failure")
            }
        }
        XCTAssertThrowsError(try AIResponseDecoder.decode(envelope(status: "failed", output: []))) { error in
            switch error {
            case OpenAIError.responseFailed: break
            default: XCTFail("Expected provider failure")
            }
        }
    }

    func testDiagnosticsWhitelistMetadataAndNeverPersistContentOrArguments() throws {
        var json = envelope(status: "private-status-value", output: [
            functionCall(arguments: "{\"text\":\"private-argument-value\"}"),
            ["type": "private-output-value", "content": "private-message-value"]
        ])
        json["incomplete_details"] = ["reason": "private-reason-value"]
        let metadata = AIResponseMetadata(json: json)
        let data = try JSONSerialization.data(withJSONObject: metadata.diagnosticValues, options: .sortedKeys)
        let encoded = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(encoded.contains("private-"))
        XCTAssertEqual(metadata.status, "unknown")
        XCTAssertEqual(metadata.incompleteReason, "unknown")
        XCTAssertEqual(metadata.outputTypes, ["function_call", "other"])
    }

    @MainActor
    func testDrawingOutputLimitIsBoundedAndReservationMatchesTheSameLimit() {
        XCTAssertEqual(OpenAIClient.outputTokenLimit(reasoningEffort: "none"), 800)
        XCTAssertEqual(OpenAIClient.outputTokenLimit(reasoningEffort: "low"), 1600)
        XCTAssertEqual(OpenAIClient.outputTokenLimit(reasoningEffort: "none", maxOutputTokens: 100_000), 32_768)
        XCTAssertEqual(OpenAIClient.outputTokenLimit(reasoningEffort: "low", maxOutputTokens: -1), 256)
        // Keep input above the minimum reservation so this isolates output cost.
        let instructions = String(repeating: "x", count: 8192)
        let normal = OpenAIClient.reservationEstimate(input: [], tools: [], instructions: instructions)
        let drawing = OpenAIClient.reservationEstimate(input: [], tools: [], instructions: instructions, maxOutputTokens: 32_768)
        let excessive = OpenAIClient.reservationEstimate(input: [], tools: [], instructions: instructions, maxOutputTokens: 100_000)
        XCTAssertEqual(drawing, excessive, accuracy: 0.0000001)
        let outputRate = AIModelRates.standard(for: OpenAIClient.model).output
        XCTAssertEqual(drawing - normal, Double(32_768 - 800) * outputRate / 1_000_000, accuracy: 0.0000001)
    }
}
