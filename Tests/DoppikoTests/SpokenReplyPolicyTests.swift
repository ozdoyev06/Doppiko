import XCTest
@testable import Doppiko

final class SpokenReplyPolicyTests: XCTestCase {
    func testPointCuesKeepAllSentencesAndOriginalScript() {
        for phrase in ["Aquí hay dos archivos. Este es menor. Ocupa 128 bytes.",
                       "この二つを比べます。こちらが小さいです。128バイトです。",
                       "هذا هو الملف الأول. حجمه أصغر. ويبلغ ١٢٨ بايت.",
                       "Voici le premier. Il est plus petit. Il pèse 128 octets."] {
            XCTAssertEqual(SpokenReplyPolicy.pointCue(phrase), phrase)
        }
    }

    func testShortLiteralAnswersRemainUnchanged() {
        for literal in ["Готово", "Готово.", "Нет — файл не сохранён.", "Да?!", "Расстояние — 3.14 м. Скорость — 2.5 км/ч."] {
            XCTAssertEqual(SpokenReplyPolicy.text(literal), literal)
        }
        XCTAssertEqual(SpokenReplyPolicy.text("  Готово.\n"), "Готово.")
        XCTAssertEqual(SpokenReplyPolicy.text(" \n\t "), "")
    }

    func testOnlyTwoCompleteRussianSentencesAreSpoken() {
        let first = "Рисунок создан в отдельном окне."
        let second = "Красный круг находится слева, а синий квадрат — справа."
        let rest = "Дополнительные подробности остаются в чате. " + String(repeating: "Ещё одно пояснение. ", count: 20)
        XCTAssertEqual(SpokenReplyPolicy.text(first + " " + second + " " + rest), first + " " + second)
    }

    func testSecondSentenceIsOmittedWholeWhenItWouldExceedPreferredLength() {
        let first = "Результат проверен: " + String(repeating: "данные совпадают, ", count: 10) + "ошибок нет."
        let second = "Дополнительные подробности и последовательность проверки доступны в тексте ответа."
        XCTAssertLessThanOrEqual(first.count, SpokenReplyPolicy.preferredCharacters)
        XCTAssertGreaterThan((first + " " + second).count, SpokenReplyPolicy.preferredCharacters)
        XCTAssertEqual(SpokenReplyPolicy.text(first + " " + second), first)
    }

    func testDecimalsUnitsAbbreviationsAndClosingQuotesStayWithTheirSentences() {
        let first = "А. С. Пушкин изображён рядом с г. Алматы, т. е. слева от подписи."
        let second = "Расстояние — 3.14 м, масса — 2,5 кг, размер — 10 см."
        XCTAssertEqual(SpokenReplyPolicy.text(first + " " + second + " Третье предложение не озвучивается."), first + " " + second)
        let quoted = "Он сказал: „Готово!“ Следующий шаг выполнен."
        XCTAssertEqual(SpokenReplyPolicy.text(quoted + " Остальное в чате."), quoted)
        let dimensions = "Размер — 10 см. по ширине и 5 см. по высоте. Остальное в чате."
        XCTAssertEqual(SpokenReplyPolicy.text(dimensions), dimensions)
    }

    func testMarkdownCodeURLsAndCitationsAreNotReadAloud() {
        let raw = """
        # **Готово.** [1]
        ```swift
        doNotSpeakThisCode()
        ```
        - Откройте [готовый рисунок](https://example.com/art). 【2†source】
        https://example.com/private
        Дополнительное пояснение остаётся в чате.
        """
        XCTAssertEqual(SpokenReplyPolicy.text(raw), "Готово. Откройте готовый рисунок.")
        XCTAssertEqual(SpokenReplyPolicy.text("~~~text\nDo not speak this block\n~~~"), "")
    }

    func testLongFirstSentenceUsesAWholeWordBoundaryAndEllipsisWithoutDetachedNumber() {
        let lead = String(repeating: "слово ", count: 52)
        let raw = lead + "3.14 километра до следующего объекта " + String(repeating: "с подробностями ", count: 30)
        let spoken = SpokenReplyPolicy.text(raw)
        XCTAssertEqual(spoken, lead.trimmingCharacters(in: .whitespaces) + "…")
        XCTAssertLessThanOrEqual(spoken.count, SpokenReplyPolicy.maximumCharacters)
        XCTAssertFalse(spoken.contains("3.14"), "The number must not survive without its clipped unit")
        XCTAssertFalse(spoken.contains("километр"))
        XCTAssertEqual(SpokenReplyPolicy.text(String(repeating: "я", count: 400)), "…", "A single oversized token must not be cut into a different word")
    }

    func testACompleteFirstSentenceMayUseTheHardBudgetWithoutBeingCut() {
        let first = String(repeating: "Согласовано ", count: 23) + "готово."
        XCTAssertGreaterThan(first.count, SpokenReplyPolicy.preferredCharacters)
        XCTAssertLessThanOrEqual(first.count, SpokenReplyPolicy.maximumCharacters)
        XCTAssertEqual(SpokenReplyPolicy.text(first + " Следующее пояснение остаётся в чате."), first)
    }
}
