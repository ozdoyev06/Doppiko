import XCTest
@testable import Doppiko

final class OpenAIClientTests: XCTestCase {
    func testTerraCacheReadsAndWritesAreNotDoubleCounted() {
        let usage = AIUsage(json: ["input_tokens": 10_000, "output_tokens": 1000,
            "input_tokens_details": ["cached_tokens": 6000, "cache_write_tokens": 2000]], model: "gpt-6.1-terra")
        // 2000 ordinary + 6000 cached + 2000 writes + 1000 output.
        XCTAssertEqual(usage.estimatedCost, 0.0098, accuracy: 0.00000001)
    }
    func testOptionalLunaRouterKeepsItsOwnPrices() {
        let usage = AIUsage(json: ["input_tokens": 10_000, "output_tokens": 1000,
            "input_tokens_details": ["cached_tokens": 6000, "cache_write_tokens": 2000]], model: OpenAIModels.routing)
        XCTAssertEqual(usage.estimatedCost, 0.00101, accuracy: 0.00000001)
        XCTAssertEqual(OpenAIModels.assistant, OpenAIModels.assistantModel(on: Date()))
        XCTAssertEqual(OpenAIModels.routing, "gpt-6-luna")
    }
    @MainActor
    func testReservationPersistsBeforeNetworkAndReconcilesOnlyOnce() async throws {
        let suite = "DoppikoBudgetTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let r = try ledger.reserve(0.03)
        XCTAssertEqual(BudgetLedger(defaults: defaults).estimatedSpent, 0.03, accuracy: 0.000001)
        ledger.settle(r, actual: 0.001)
        ledger.settle(r, actual: 0)
        XCTAssertEqual(ledger.estimatedSpent, 0.001, accuracy: 0.000001)
        XCTAssertEqual(ledger.taskSpent, 0.001, accuracy: 0.000001)
    }
    @MainActor
    func testNewTaskDoesNotForgetOutstandingOldTaskCost() async throws {
        let suite = "DoppikoBudgetTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let old = try ledger.reserve(0.03)
        ledger.beginTask()
        _ = try ledger.reserve(0.02)
        ledger.settle(old, actual: 0.001)
        XCTAssertEqual(ledger.taskSpent, 0.02, accuracy: 0.000001)
        XCTAssertEqual(ledger.estimatedSpent, 0.021, accuracy: 0.000001)
    }
    @MainActor
    func testTaskAndTotalLimitsRejectBeforeNetwork() async throws {
        let suite = "DoppikoBudgetTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.taskLimitEnabled = true
        ledger.beginTask()
        _ = try ledger.reserve(0.04)
        XCTAssertThrowsError(try ledger.reserve(0.02))
        ledger.beginTask()
        ledger.totalLimit = 0.041
        XCTAssertThrowsError(try ledger.reserve(0.002))
        XCTAssertEqual(ledger.estimatedSpent, 0.04, accuracy: 0.000001)
    }
}
