import Foundation
import SwiftUI

struct SpreadsheetPracticeView: View {
    let language: AppLanguage
    @Environment(\.dismiss) private var dismiss
    @State private var practice = SpreadsheetPractice()
    @State private var isPracticing = false
    @State private var formula = ""
    @State private var total = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Text(copy("Try it yourself", "Теперь сам"))
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(copy("Close", "Закрыть")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if isPracticing {
                exercise
            } else {
                example
            }
        }
        .padding(24)
        .frame(width: 450)
    }

    private var example: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(copy("Example: add a column in Excel", "Пример: сложи числа в столбце Excel"))
                .font(.headline)
            worksheet(SpreadsheetPractice.exampleValues)
            Text(copy(
                "Select B5, type \(SpreadsheetPractice.exampleFormula), then press Enter. The result is 35.",
                "Выбери B5, введи =СУММ(B2:B4) и нажми Enter. Результат: 35."
            ))
            Button(copy("Try it yourself", "Попробовать самому")) { isPracticing = true }
                .buttonStyle(.borderedProminent)
        }
    }

    private var exercise: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(copy("Add the new values with a SUM formula.", "Сложи новые числа формулой СУММ."))
                .font(.headline)
            worksheet(practice.values)
            TextField(copy("Formula for B5", "Формула для B5"), text: $formula)
                .textFieldStyle(.roundedBorder)
                .disabled(practice.solved)
                .onChange(of: formula) { _, _ in practice.answerChanged() }
            TextField(copy("Result", "Результат"), text: $total)
                .textFieldStyle(.roundedBorder)
                .disabled(practice.solved)
                .onChange(of: total) { _, _ in practice.answerChanged() }

            if practice.usedHint {
                Text(copy("Hint: the range begins at B2 and ends at B4. In Excel, a colon connects the two cells in a range.",
                          "Подсказка: диапазон начинается с B2 и заканчивается B4. В Excel между адресами границ диапазона ставят двоеточие."))
                    .foregroundStyle(.secondary)
            }
            if let feedback {
                Text(feedback)
            }
            HStack {
                if practice.solved {
                    Button(copy("New numbers", "Новые числа")) {
                        practice.nextExercise()
                        formula = ""
                        total = ""
                    }
                } else {
                    Button(copy("Check", "Проверить")) {
                        practice.submit(formula: formula, total: total)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(formula.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              total.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(copy("Hint", "Подсказка")) { practice.revealHint() }
                        .disabled(practice.usedHint)
                }
            }
        }
    }

    private func worksheet(_ values: [Int]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
            GridRow {
                Text(copy("Cell", "Ячейка"))
                Text(copy("Value", "Значение"))
            }
            .font(.caption.bold())
            .foregroundStyle(.secondary)
            ForEach(values.indices, id: \.self) { row in
                GridRow {
                    Text("B\(row + 2)")
                    Text("\(values[row])").monospacedDigit()
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private var feedback: String? {
        switch practice.result {
        case .unanswered: return nil
        case .checkFormula:
            return copy("Use SUM and check the range in your formula.", "Проверь функцию СУММ и диапазон в формуле.")
        case .checkTotal:
            return copy("The formula is right. Check the total.", "Формула верная. Проверь итоговое число.")
        case .solvedUnaided:
            return copy("Correct! You solved it without a hint.", "Верно! Ты решил без подсказки.")
        case .solvedWithHint:
            return copy("Correct! Try the next one without a hint.", "Верно! Попробуй следующую задачу без подсказки.")
        }
    }

    private func copy(_ english: String, _ russian: String) -> String {
        language.text(english, russian)
    }
}
