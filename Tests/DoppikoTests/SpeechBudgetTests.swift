import Foundation
import XCTest
@testable import Doppiko

final class SpeechBudgetTests: XCTestCase {
    @MainActor
    func testShortConfirmationsHaveHeadroomAndLongRepliesKeepTheBoundedMaximum() {
        XCTAssertEqual(OpenAIClient.speechOutputTokenLimit(for: "Done."), 256)
        XCTAssertEqual(OpenAIClient.speechOutputTokenLimit(for: String(repeating: "a", count: 100)), 528)
        XCTAssertEqual(OpenAIClient.speechOutputTokenLimit(for: String(repeating: "a", count: 450)), 1536)
        XCTAssertLessThan(OpenAIClient.speechReservation(for: "Done."), 0.007)
    }

    @MainActor
    func testEveryPayloadCapIsFullyReservedAtTheHighestOutputRateWithUTF8Input() throws {
        for spoken in ["Done.", "Готово.", String(repeating: "a", count: 100), String(repeating: "a", count: 450), String(repeating: "🙂", count: 450)] {
            let event = OpenAIClient.speechResponseEvent(for: spoken)
            let response = try XCTUnwrap(event["response"] as? [String: Any])
            let cap = try XCTUnwrap(response["max_output_tokens"] as? Int)
            let instructions = try XCTUnwrap(response["instructions"] as? String)
            let outputMaximum = Double(cap) * 20 / 1_000_000
            let inputMaximum = Double(spoken.utf8.count + instructions.utf8.count + 1024) * 0.60 / 1_000_000
            XCTAssertGreaterThanOrEqual(cap, 256)
            XCTAssertLessThanOrEqual(cap, 1536)
            XCTAssertGreaterThanOrEqual(OpenAIClient.speechReservation(for: spoken) + 0.0000000001, outputMaximum + inputMaximum)
        }
        XCTAssertGreaterThan(OpenAIClient.speechReservation(for: String(repeating: "🙂", count: 450)),
                             OpenAIClient.speechReservation(for: String(repeating: "a", count: 450)))
    }

    @MainActor
    func testShortConfirmationStillFitsAfterDrawingWithoutRaisingTaskBudget() throws {
        let suite = "SpeechDrawingBudgetTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.taskLimitEnabled = true
        ledger.beginTask()
        let drawing = try ledger.reserve(0.04)
        ledger.settle(drawing, actual: 0.04)
        XCTAssertNoThrow(try ledger.reserve(OpenAIClient.speechReservation(for: "Done.")))
        XCTAssertLessThan(ledger.taskSpent, 0.05)
        XCTAssertEqual(ledger.taskLimit, 0.05)
        XCTAssertThrowsError(try ledger.reserve(OpenAIClient.speechReservation(for: String(repeating: "a", count: 450))))
    }
}
