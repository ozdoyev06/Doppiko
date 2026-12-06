import Foundation

/// The practice lesson runs locally and never sends worksheet answers to the chat.
struct SpreadsheetPractice {
    static let exampleValues = [12, 9, 14]
    static let exampleFormula = "=SUM(B2:B4)"

    enum Result: Equatable {
        case unanswered, checkFormula, checkTotal, solvedUnaided, solvedWithHint
    }

    private static let practiceSets = [[17, 28, 36], [14, 23, 19], [26, 15, 32]]
    private var index = 0
    private(set) var usedHint = false
    private(set) var result: Result = .unanswered

    var values: [Int] { Self.practiceSets[index] }
    var solved: Bool { result == .solvedUnaided || result == .solvedWithHint }

    mutating func revealHint() {
        guard !solved else { return }
        usedHint = true
    }

    mutating func answerChanged() {
        guard !solved else { return }
        result = .unanswered
    }

    mutating func submit(formula: String, total: String) {
        guard !solved else { return }
        let normalized = formula.filter { !$0.isWhitespace && $0 != "$" }.uppercased()
        guard normalized == "=SUM(B2:B4)" || normalized == "=СУММ(B2:B4)" else {
            result = .checkFormula
            return
        }
        guard Int(total.trimmingCharacters(in: .whitespacesAndNewlines)) == values.reduce(0, +) else {
            result = .checkTotal
            return
        }
        result = usedHint ? .solvedWithHint : .solvedUnaided
    }

    mutating func nextExercise() {
        guard solved else { return }
        index = (index + 1) % Self.practiceSets.count
        usedHint = false
        result = .unanswered
    }
}
