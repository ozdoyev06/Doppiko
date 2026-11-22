import Foundation
import XCTest
@testable import Doppiko

final class BudgetTaskLimitTests: XCTestCase {
    @MainActor
    func testUnlimitedModeSurvivesRestartAndKeepsAccountingAndDiagnosticCeiling() throws {
        try withDefaults { defaults in
            let ledger = BudgetLedger(defaults: defaults)
            ledger.totalLimit = 0.01
            ledger.taskLimitEnabled = true
            ledger.spendingLimitsEnabled = false
            let r = try ledger.reserve(0.50)
            ledger.settle(r, actual: 0.30)
            let reopened = BudgetLedger(defaults: defaults)
            XCTAssertTrue(reopened.remaining.isInfinite)
            XCTAssertEqual(reopened.estimatedSpent, 0.30, accuracy: 0.000001)
            XCTAssertNoThrow(try reopened.reserve(11))
            XCTAssertThrowsError(try BudgetLedger(defaults: defaults, taskCeiling: 0.01).reserve(0.02))
            reopened.spendingLimitsEnabled = true
            XCTAssertThrowsError(try reopened.reserve(0.01))
        }
    }
    @MainActor
    func testDiagnosticCeilingPreservesPersonalLimitsEvenIfTheRunEndsEarly() throws {
        try withDefaults { defaults in
            let bounded = BudgetLedger(defaults: defaults, taskCeiling: 0.12)
            let reservation = try bounded.reserve(0.08)
            XCTAssertEqual(bounded.taskRemaining, 0.04, accuracy: 0.000001)
            XCTAssertThrowsError(try bounded.reserve(0.05))
            bounded.settle(reservation, actual: 0.01)
            let normal = BudgetLedger(defaults: defaults)
            XCTAssertFalse(normal.taskLimitEnabled)
            XCTAssertEqual(normal.estimatedSpent, 0.01, accuracy: 0.000001)
        }
    }
    @MainActor
    func testDefaultTaskCanSpendPastFormerFiveCentLimit() throws {
        try withDefaults { defaults in
            let ledger = BudgetLedger(defaults: defaults)
            ledger.beginTask()
            XCTAssertFalse(ledger.taskLimitEnabled)
            XCTAssertEqual(ledger.taskLimit, 0.05)
            _ = try ledger.reserve(0.06)
            XCTAssertEqual(ledger.taskSpent, 0.06, accuracy: 0.0000001)
            XCTAssertEqual(ledger.estimatedSpent, 0.06, accuracy: 0.0000001)
            XCTAssertEqual(ledger.taskRemaining, ledger.remaining, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testSavedLegacyNumericTaskLimitDoesNotEnableItOrEraseSpending() throws {
        try withDefaults { defaults in
            defaults.set(0.05, forKey: "doppiko.budget.taskLimit")
            defaults.set(1.25, forKey: "doppiko.budget.total")
            let ledger = BudgetLedger(defaults: defaults)
            XCTAssertFalse(ledger.taskLimitEnabled)
            XCTAssertEqual(ledger.estimatedSpent, 1.25, accuracy: 0.0000001)
            ledger.beginTask()
            _ = try ledger.reserve(0.20)
            let reloaded = BudgetLedger(defaults: defaults)
            XCTAssertFalse(reloaded.taskLimitEnabled)
            XCTAssertEqual(reloaded.estimatedSpent, 1.45, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testExplicitOptInPersistsAndRejectsSpendingAboveTheChosenTaskCap() throws {
        try withDefaults { defaults in
            let first = BudgetLedger(defaults: defaults)
            first.taskLimitEnabled = true
            let ledger = BudgetLedger(defaults: defaults)
            XCTAssertTrue(ledger.taskLimitEnabled)
            ledger.beginTask()
            _ = try ledger.reserve(0.04)
            XCTAssertThrowsError(try ledger.reserve(0.02))
            XCTAssertEqual(ledger.estimatedSpent, 0.04, accuracy: 0.0000001)
            XCTAssertEqual(ledger.taskRemaining, 0.01, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testTotalCapStillAppliesWhenTaskCapIsDisabled() throws {
        try withDefaults { defaults in
            let ledger = BudgetLedger(defaults: defaults)
            ledger.totalLimit = 0.07
            ledger.beginTask()
            _ = try ledger.reserve(0.06)
            XCTAssertThrowsError(try ledger.reserve(0.02))
            XCTAssertEqual(ledger.estimatedSpent, 0.06, accuracy: 0.0000001)
            XCTAssertEqual(ledger.taskSpent, 0.06, accuracy: 0.0000001)
            XCTAssertEqual(ledger.taskRemaining, 0.01, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testEnablingOrDisablingTaskCapNeverResetsRecordedTaskCost() throws {
        try withDefaults { defaults in
            let ledger = BudgetLedger(defaults: defaults)
            ledger.beginTask()
            _ = try ledger.reserve(0.06)
            ledger.taskLimitEnabled = true
            XCTAssertEqual(ledger.taskSpent, 0.06, accuracy: 0.0000001)
            XCTAssertEqual(ledger.taskRemaining, 0)
            XCTAssertThrowsError(try ledger.reserve(0.001))
            ledger.taskLimitEnabled = false
            _ = try ledger.reserve(0.02)
            XCTAssertEqual(ledger.taskSpent, 0.08, accuracy: 0.0000001)
            XCTAssertEqual(BudgetLedger(defaults: defaults).estimatedSpent, 0.08, accuracy: 0.0000001)
            XCTAssertFalse(BudgetLedger(defaults: defaults).taskLimitEnabled)
        }
    }

    @MainActor
    func testReconciliationAndNewTasksKeepOutstandingCostsWhenUncapped() throws {
        try withDefaults { defaults in
            let ledger = BudgetLedger(defaults: defaults)
            ledger.beginTask()
            let previous = try ledger.reserve(0.08)
            ledger.beginTask()
            let current = try ledger.reserve(0.07)
            ledger.settle(previous, actual: 0.02)
            XCTAssertEqual(ledger.taskSpent, 0.07, accuracy: 0.0000001)
            XCTAssertEqual(ledger.estimatedSpent, 0.09, accuracy: 0.0000001)
            ledger.settle(current, actual: 0.03)
            ledger.settle(current, actual: 0)
            XCTAssertEqual(ledger.taskSpent, 0.03, accuracy: 0.0000001)
            XCTAssertEqual(ledger.estimatedSpent, 0.05, accuracy: 0.0000001)
            XCTAssertEqual(BudgetLedger(defaults: defaults).estimatedSpent, 0.05, accuracy: 0.0000001)
        }
    }

    @MainActor
    func testEnabledTaskRemainingNeverExceedsTheTotalFundsLeft() throws {
        try withDefaults { defaults in
            let ledger = BudgetLedger(defaults: defaults)
            ledger.taskLimitEnabled = true
            ledger.totalLimit = 0.045
            ledger.beginTask()
            _ = try ledger.reserve(0.04)
            XCTAssertEqual(ledger.taskRemaining, 0.005, accuracy: 0.0000001)
        }
    }

    @MainActor
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "BudgetTaskLimitTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }
}
