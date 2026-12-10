import Foundation
import XCTest
@testable import Doppiko

final class EconomyModelPolicyTests: XCTestCase {
    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    func testExplicitLunaLowSelectionDoesNotAutoSwitchAndAuxiliaryAudioKeepsItsOwnSchedule() {
        XCTAssertEqual(OpenAIModels.assistant, "gpt-6-luna")
        XCTAssertEqual(OpenAIModels.displayName, "GPT-6 Luna")
        for timestamp in ["2026-11-17T00:00:00Z", "2026-12-10T23:59:59Z", "2026-12-11T00:00:00Z", "2027-01-01T00:00:00Z"] {
            XCTAssertEqual(OpenAIModels.assistantModel(on: date(timestamp)), "gpt-6-luna")
        }
        XCTAssertEqual(OpenAIModels.speechModel(on: date("2027-01-05T23:59:59Z")), "gpt-4o-mini-tts-2025-12-15")
        XCTAssertEqual(OpenAIModels.speechModel(on: date("2027-01-06T00:00:00Z")), "gpt-realtime-2.1-mini")
        XCTAssertEqual(OpenAIModels.transcriptionModel(on: date("2027-02-25T23:59:59Z")), "gpt-4o-mini-transcribe-2025-12-15")
        XCTAssertEqual(OpenAIModels.transcriptionModel(on: date("2027-02-26T00:00:00Z")), "gpt-transcribe")
    }

    func testModelPricesAndCacheAccountingUseSelectedLunaRates() {
        let nano = AIModelRates.standard(for: "gpt-5-nano")
        XCTAssertEqual(nano.input, 0.05)
        XCTAssertEqual(nano.cachedInput, 0.005)
        XCTAssertEqual(nano.output, 0.40)
        let usage = AIUsage(json: ["input_tokens": 10000, "output_tokens": 1000,
            "input_tokens_details": ["cached_tokens": 6000, "cache_write_tokens": 2000]], model: "gpt-5-nano")
        XCTAssertEqual(usage.estimatedCost, 0.00063, accuracy: 0.00000001)
        XCTAssertLessThan(nano.input, AIModelRates.standard(for: "gpt-6.1-terra").input)
        let luna = AIModelRates.standard(for: OpenAIModels.assistant)
        XCTAssertEqual(luna.input, 0.10)
        XCTAssertEqual(luna.cachedInput, 0.01)
        XCTAssertEqual(luna.cacheWrite, 0.125)
        XCTAssertEqual(luna.output, 0.50)
        let terra = AIModelRates.standard(for: "gpt-6.1-terra")
        XCTAssertEqual(terra.input, 1)
    }

    func testLegacyNanoNeverReceivesUnsupportedNoneReasoningOrOriginalImageDetail() {
        XCTAssertEqual(OpenAIModels.reasoningEffort("none", model: "gpt-5-nano"), "minimal")
        XCTAssertEqual(OpenAIModels.reasoningEffort("low", model: "gpt-5-nano"), "low")
        XCTAssertEqual(OpenAIModels.reasoningEffort("none", model: "gpt-6-luna"), "low")
        XCTAssertEqual(OpenAIModels.reasoningEffort("none", model: "gpt-6.1-terra", tools: [["type": "computer"]]), "none")
        XCTAssertEqual(OpenAIModels.reasoningEffort("low", model: "gpt-6.1-terra", tools: [["type": "computer"]]), "low")
        let input: [[String: Any]] = [["role":"user", "content":[
            ["type":"input_text", "text":"Exact screenshot pixels: 1280x800"],
            ["type":"input_image", "image_url":"data:image/png;base64,fixture", "detail":"original"]]]]
        let wire = OpenAIClient.compatibleInput(input, model: "gpt-5-nano")
        let parts = wire[0]["content"] as! [[String: Any]]
        XCTAssertEqual(parts[1]["detail"] as? String, "auto")
        XCTAssertEqual(parts[1]["image_url"] as? String, "data:image/png;base64,fixture")
        XCTAssertEqual(parts[0]["text"] as? String, "Exact screenshot pixels: 1280x800")
        XCTAssertEqual((OpenAIClient.compatibleInput(input, model: "gpt-6-luna")[0]["content"] as! [[String: Any]])[1]["detail"] as? String, "original")
    }

    @MainActor
    func testSearchRequiresLowReasoningAndMatchingOutputReservationWithoutRaisingPlainChat() {
        for type in ["web_search", "web_search_preview"] {
            let tools: [[String: Any]] = [["type": type]]
            XCTAssertEqual(OpenAIModels.reasoningEffort("none", model: "gpt-5-nano", tools: tools), "low")
            XCTAssertEqual(OpenAIModels.reasoningEffort("low", model: "gpt-5-nano", tools: tools), "low")
        }
        XCTAssertEqual(OpenAIModels.reasoningEffort("none", model: "gpt-5-nano", tools: AppModel.canvasTools), "minimal")
        XCTAssertEqual(OpenAIModels.reasoningEffort("none", model: "gpt-6-luna", tools: [["type": "web_search"]]), "low")
        XCTAssertEqual(OpenAIClient.outputTokenLimit(reasoningEffort: "none"), 800)
        let search: [[String: Any]] = [["type": "web_search"]]
        if OpenAIClient.model.hasPrefix("gpt-5-nano") {
            XCTAssertEqual(OpenAIClient.outputTokenLimit(reasoningEffort: "none", tools: search), 1600)
            XCTAssertEqual(OpenAIClient.reservationEstimate(input: [], tools: search, instructions: ""),
                           OpenAIClient.reservationEstimate(input: [], tools: search, instructions: "", reasoningEffort: "low"),
                           accuracy: 0.00000001)
        }
        XCTAssertEqual(OpenAIClient.outputTokenLimit(reasoningEffort: "none", maxOutputTokens: 256, tools: search), 256)
    }
}
