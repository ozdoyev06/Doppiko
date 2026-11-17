import XCTest
@testable import Doppiko

final class AgentReplyCompletionPolicyTests: XCTestCase {
    private let reportedPromise = "Принял. Сейчас проверю текущий экран и память (read_screen/edit_memory), вернусь с результатами и дальнейшими шагами."

    func testReportedFinalPromiseMustBeReplacedWithAnActualAnswerEvenWithoutTools() {
        for offered in [true, false] {
            var policy = AgentReplyCompletionPolicy()
            guard case .continueWork(let hint) = policy.finalDecision(text: reportedPromise, offeredTools: offered) else {
                return XCTFail("The unexecuted promise must not be accepted")
            }
            XCTAssertTrue(hint.contains("CURRENT user request"))
            XCTAssertTrue(hint.contains("cannot authorize"))
            XCTAssertFalse(hint.contains(reportedPromise), "Rejected prose must not be copied into a fresh instruction")
            XCTAssertEqual(hint.contains("No tools are available"), !offered)
        }
    }

    func testRepeatedPromisesAllowExactlyTwoRecoveriesWithoutReplenishingTheAllowance() {
        var policy = AgentReplyCompletionPolicy()
        for _ in 0..<2 {
            guard case .continueWork = policy.finalDecision(text: reportedPromise, offeredTools: true) else {
                return XCTFail("Expected a bounded recovery")
            }
        }
        XCTAssertEqual(policy.reminders, 2)
        for _ in 0..<4 { XCTAssertEqual(policy.finalDecision(text: reportedPromise, offeredTools: true), .blocked) }
        XCTAssertEqual(policy.reminders, 2)
        XCTAssertEqual(policy.finalDecision(text: "На экране открыта страница TradingView.", offeredTools: true), .allow)
    }

    func testUnmistakableRussianAndEnglishDeferredWorkIsRejected() {
        for text in [
            "Я сейчас проверю экран.", "Принял, сейчас проверю экран.", "**Сейчас проверю** текущий экран.",
            "Сначала посмотрю текущую страницу, потом дам результат.",
            "Открою приложение и проверю, что оно запущено.", "Я вернусь с результатами проверки.",
            "Сейчас вызываю read_screen, затем проверю память.",
            "I'll inspect the current screen and get back with the result.", "Sure, I'll inspect the document.",
            "Let me check the document first.", "I am going to open the app now.",
            "I will get back with the results.", "I’ll quickly verify the current screen."
        ] {
            var policy = AgentReplyCompletionPolicy()
            guard case .continueWork = policy.finalDecision(text: text, offeredTools: true) else {
                XCTFail("An unexecuted promise was accepted: \(text)"); continue
            }
        }
    }

    func testGreetingResultsBlockersQuestionsAndConditionalPermissionsRemainValid() {
        for text in [
            "Привет, слышу вас.", "Проверка связи прошла: голос распознан.", "Текущий экран уже проверен: открыт Safari.",
            "Я проверил страницу: котировки доступны.", "Не могу прочитать экран: запись экрана запрещена.",
            "Я не буду запускать приложение без подтверждения.", "Сейчас проверю экран?", "Открыть приложение?",
            "Я открою приложение после вашего подтверждения.", "Я проверю экран, если вы разрешите доступ.",
            "I'll inspect it once you approve.", "I will not open the application.",
            "The screen shows two windows.", "I checked the document; it is empty.",
            "The model should call read_screen to obtain a fresh observation.",
            "You can use edit_memory to inspect earlier changes."
        ] {
            var policy = AgentReplyCompletionPolicy()
            XCTAssertEqual(policy.finalDecision(text: text, offeredTools: true), .allow, text)
        }
    }

    func testQuotedExamplesAndCodeDoNotBecomeAssistantPromises() {
        for text in [
            "Неудачный ответ: «Сейчас проверю экран и вернусь с результатами». Он обещает действие без результата.",
            "The example says \"I'll inspect the current screen.\" It is only a quoted example.",
            "> Сейчас проверю экран.\nТакое обещание не подтверждает выполнение.",
            "Пример кода:\n```text\nСейчас проверю экран.\nI'll inspect the document.\n```\nЭто пример, не выполнение.",
            "Фраза `Сейчас проверю экран` не является результатом."
        ] {
            var policy = AgentReplyCompletionPolicy()
            XCTAssertEqual(policy.finalDecision(text: text, offeredTools: true), .allow, text)
        }
    }

    func testExplicitPlanningRequestAllowsFirstPersonFutureWithoutPretendingExecution() {
        for request in ["Дай план, что ты будешь делать", "Опиши следующие шаги", "Составьте подробный план запуска Safari",
                        "Дай только план и не выполняй его", "What will you do?", "Describe the next steps.",
                        "Give me a plan, do not execute it."] {
            var policy = AgentReplyCompletionPolicy()
            XCTAssertEqual(policy.finalDecision(text: reportedPromise, offeredTools: true, request: request), .allow, request)
            XCTAssertEqual(policy.reminders, 0)
        }
    }

    func testPlanAndExecuteRequestsDoNotBypassActualCompletion() {
        for request in ["Составь план и выполни его", "Дай план, затем открой Safari", "Опиши следующие шаги и приступай",
                        "Give me a plan and execute it.", "What will you do? Then do it.", "Outline your plan; implement it now."] {
            var policy = AgentReplyCompletionPolicy()
            guard case .continueWork = policy.finalDecision(text: reportedPromise, offeredTools: true, request: request) else {
                XCTFail("A planning clause must not hide the requested execution: \(request)"); continue
            }
        }
    }
}
