import XCTest
@testable import Doppiko

final class SpreadsheetPracticeTests: XCTestCase {
    func testRejectsWrongFormulaAndTotalBeforePassing() {
        var practice = SpreadsheetPractice()
        practice.submit(formula: "=SUM(B2:B3)", total: "81")
        XCTAssertEqual(practice.result, .checkFormula)
        practice.answerChanged()
        XCTAssertEqual(practice.result, .unanswered)
        practice.submit(formula: "=SUM(B2:B4)", total: "80")
        XCTAssertEqual(practice.result, .checkTotal)
        practice.submit(formula: " =sum($B$2 : $B$4) ", total: " 81 ")
        XCTAssertEqual(practice.result, .solvedUnaided)
        XCTAssertTrue(practice.solved)
    }

    func testHintIsRecordedAndNextExerciseResetsIt() {
        var practice = SpreadsheetPractice()
        let previousValues = practice.values
        practice.nextExercise()
        XCTAssertEqual(practice.values, previousValues)
        practice.revealHint()
        practice.submit(formula: "=сумм(B2:B4)", total: "81")
        XCTAssertEqual(practice.result, .solvedWithHint)
        practice.nextExercise()
        XCTAssertNotEqual(practice.values, previousValues)
        XCTAssertFalse(practice.usedHint)
        XCTAssertEqual(practice.result, .unanswered)
        practice.submit(formula: "=SUM(B2:B4)", total: "56")
        XCTAssertEqual(practice.result, .solvedUnaided)
    }

    func testCompletedAttemptIsNotReclassified() {
        var practice = SpreadsheetPractice()
        practice.submit(formula: "=SUM(B2:B4)", total: "81")
        practice.revealHint()
        practice.answerChanged()
        practice.submit(formula: "", total: "")
        XCTAssertFalse(practice.usedHint)
        XCTAssertEqual(practice.result, .solvedUnaided)
    }
}
