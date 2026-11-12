import Foundation
import XCTest
@testable import Doppiko

final class BudgetNoDailyLimitTests: XCTestCase {
    @MainActor
    func testLegacyDailyCapIsRemovedAndCannotRejectANewTask() throws {
        let suite = "BudgetNoDailyLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0.01, forKey: "doppiko.budget.dailyLimit")
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()

        XCTAssertNil(defaults.object(forKey: "doppiko.budget.dailyLimit"))
        XCTAssertNoThrow(try ledger.reserve(0.02))
        XCTAssertEqual(ledger.dailySpent, 0.02, accuracy: 0.0000001)
        XCTAssertEqual(ledger.totalLimit, 9)
        XCTAssertEqual(ledger.taskLimit, 0.05)
    }

    @MainActor
    func testDailySpendingAboveFormerCapStillAllowsNewTasksAfterReload() throws {
        let suite = "BudgetNoDailyLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        for _ in 0..<14 {
            ledger.beginTask()
            let reservation = try ledger.reserve(0.04)
            ledger.settle(reservation, actual: 0.04)
        }
        XCTAssertGreaterThan(ledger.dailySpent, 0.50)
        XCTAssertEqual(ledger.estimatedSpent, 0.56, accuracy: 0.0000001)

        let reloaded = BudgetLedger(defaults: defaults)
        reloaded.beginTask()
        XCTAssertNoThrow(try reloaded.reserve(0.03))
        XCTAssertEqual(reloaded.dailySpent, 0.59, accuracy: 0.0000001)
        XCTAssertEqual(reloaded.estimatedSpent, 0.59, accuracy: 0.0000001)
        XCTAssertEqual(reloaded.taskSpent, 0.03, accuracy: 0.0000001)
    }

    @MainActor
    func testRemainingFundsAreBasedOnlyOnTotalBudget() throws {
        let suite = "BudgetNoDailyLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(2.25, forKey: "doppiko.budget.total")
        defaults.set(0.01, forKey: "doppiko.budget.dailyLimit")
        let ledger = BudgetLedger(defaults: defaults)

        XCTAssertEqual(ledger.remaining, 6.75, accuracy: 0.0000001)
        ledger.totalLimit = 8
        XCTAssertEqual(ledger.remaining, 5.75, accuracy: 0.0000001)
    }

    @MainActor
    func testTaskAndTotalGuardsStillRejectWithoutChangingRecordedSpending() throws {
        let suite = "BudgetNoDailyLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.taskLimitEnabled = true
        ledger.beginTask()
        _ = try ledger.reserve(0.04)
        XCTAssertThrowsError(try ledger.reserve(0.02))
        XCTAssertEqual(ledger.taskSpent, 0.04, accuracy: 0.0000001)

        ledger.beginTask()
        ledger.totalLimit = 0.045
        XCTAssertThrowsError(try ledger.reserve(0.006))
        XCTAssertEqual(ledger.estimatedSpent, 0.04, accuracy: 0.0000001)
        XCTAssertEqual(ledger.taskSpent, 0)
        XCTAssertEqual(ledger.remaining, 0.005, accuracy: 0.0000001)
        XCTAssertEqual(ledger.taskLimit, 0.05)
    }
}
