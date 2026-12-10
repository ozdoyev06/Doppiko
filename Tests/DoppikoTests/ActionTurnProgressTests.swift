import XCTest
#if canImport(Doppiko)
@testable import Doppiko
#endif

final class ActionTurnProgressTests: XCTestCase {
    func testAlternatingAndChangingFailuresReachRecoveryAndStop() {
        var progress = ActionTurnProgress(objective: "Save the document")
        for step in 1...12 {
            let signature = step <= 6 ? (step.isMultiple(of: 2) ? "click" : "shortcut") : "variant-\(step)"
            let decision = progress.attempt(signature)
            if step == 5 || step == 8 { XCTAssertEqual(decision, .changeStrategy) }
            if step == 12 { XCTAssertEqual(decision, .stop); break }
            progress.recordAction()
            XCTAssertTrue(progress.verify(id: step, achieved: false, evidence: "Document is read-only", signature: signature))
        }
        XCTAssertEqual(progress.blocker, "Document is read-only")
        XCTAssertFalse(progress.canConclude)
    }

    func testReceiptRequiresCurrentIDEvidenceAndNoNativeFailure() {
        var progress = ActionTurnProgress(objective: "Launch Notes")
        progress.recordAction()
        XCTAssertFalse(progress.canConclude)
        XCTAssertFalse(progress.verify(id: 0, achieved: true, evidence: "Old frame", signature: "launch"))
        XCTAssertFalse(progress.verify(id: 1, achieved: true, evidence: " ", signature: "launch"))
        progress.recordFailure("Application did not start")
        XCTAssertFalse(progress.verify(id: 1, achieved: true, evidence: "Launch attempted", signature: "launch"))
        XCTAssertTrue(progress.verify(id: 1, achieved: false, evidence: "No window", signature: "launch"))
        XCTAssertEqual(progress.blocker, "Application did not start")
    }

    func testGoalAndConfirmedEffectSurviveFailedAlternative() {
        var progress = ActionTurnProgress(objective: "Create a folder and move the report")
        progress.recordAction()
        XCTAssertTrue(progress.verify(id: 1, achieved: true, evidence: "Folder appears in Documents", signature: "create"))
        for index in 2...9 {
            _ = progress.attempt("observe-\(index)")
        }
        progress.recordAction()
        XCTAssertTrue(progress.verify(id: 2, achieved: false, evidence: "Report already exists in destination", signature: "move"))
        XCTAssertTrue(progress.context.contains("Create a folder and move the report"))
        XCTAssertTrue(progress.context.contains("Folder appears in Documents"))
        XCTAssertTrue(progress.context.contains("Report already exists"))
        progress.recordAction()
        XCTAssertTrue(progress.verify(id: 3, achieved: true, evidence: "Report found with the expected name", signature: "alternate move"))
        XCTAssertTrue(progress.canConclude)
        XCTAssertEqual(progress.attempt("next"), .proceed)
    }

    func testOnlyNewObservedEffectsResetStallCounter() {
        var progress = ActionTurnProgress(objective: "Scroll to the end")
        XCTAssertEqual(progress.attempt("scroll"), .proceed)
        progress.recordAction()
        XCTAssertTrue(progress.verify(id: 1, achieved: true, evidence: "Row 20 appears", signature: "scroll"))
        for step in 2...6 {
            _ = progress.attempt("observe-\(step)")
        }
        XCTAssertEqual(progress.attempt("scroll"), .changeStrategy)
        progress.recordAction()
        XCTAssertTrue(progress.verify(id: 2, achieved: true, evidence: "Row 20 appears", signature: "scroll",
                                      sceneAdvanced: true))
        XCTAssertEqual(progress.attempt("scroll"), .changeStrategy)
        progress.recordAction()
        XCTAssertTrue(progress.verify(id: 3, achieved: true, evidence: "Row 35 appears", signature: "scroll",
                                      sceneAdvanced: true))
        XCTAssertEqual(progress.attempt("next"), .proceed)
    }

}
