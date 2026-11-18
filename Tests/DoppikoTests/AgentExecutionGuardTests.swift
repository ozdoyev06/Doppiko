import XCTest
@testable import Doppiko

final class AgentExecutionGuardTests: XCTestCase {
    func testCompoundLaunchKeepsLaterUIAndDownloadCommandsAvailable() {
        for request in ["Открой Telegram и нажми кнопку поиска", "Открой Preview и выбери Карандаш",
                        "Open Calculator and type 2+2", "Open Preview and select Pencil", "Открой Safari и скачай файл",
                        "Открой приложение и сохрани проект", "Launch Safari and download the file",
                        "Открой Telegram и отправь сообщение", "Open Telegram and send a message"] {
            XCTAssertFalse(AgentExecutionGuard.isLaunchRequest(request), request)
        }
        for request in ["Открой Калькулятор", "Запусти Telegram", "Open Preview", "Launch Safari"] {
            XCTAssertTrue(AgentExecutionGuard.isLaunchRequest(request), request)
        }
        XCTAssertTrue(AgentExecutionGuard.requestsAction("В TradingView добавь индикатор RSI"))
    }

    func testNegatedAndGuidanceOnlyInputDoesNotAuthorizeActions() {
        for request in ["В TradingView не нажимай ничего", "Do not click any button", "Дай план: открой Telegram и нажми кнопку",
                        "Составь план как открыть Preview и выбрать инструмент", "Explain how to open Calculator and click a button"] {
            XCTAssertFalse(GUIInteractionIntent.requestsInput(request), request)
            XCTAssertFalse(AgentExecutionGuard.requestsAction(request), request)
            XCTAssertFalse(AgentExecutionGuard.isLaunchRequest(request), request)
        }
        XCTAssertFalse(GUIInteractionIntent.hasAdditionalLaunchCommand("Прочитай «нажми кнопку» как пример"))
    }

    private let launchRequest = "Запусти Motor Coast"
    private let failedLaunch = "Native launch failed: the requested identifier is not installed."
    private let launched = #"{"status":"launched","succeeded":true,"query":"Motor Coast","application":{"name":"MotorCoast","bundleID":"app.zanderrroff.motorcoast.mac","processID":714},"requiresObservation":true,"taskComplete":false}"#

    private func assertContinues(_ decision: AgentExecutionGuard.Decision,
                                 containing text: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        guard case .continueWork(let hint) = decision else {
            return XCTFail("Expected continued execution, got \(decision)", file: file, line: line)
        }
        if let text { XCTAssertTrue(hint.contains(text), hint, file: file, line: line) }
    }

    func testDeferredGameFocusResumeCreatesNeitherAnActionNorAPermanentFailure() {
        var guardState = AgentExecutionGuard(request: "Read game status", requiresAction: false)
        guardState.record(tool: "game_input", arguments: ["action": "perform", "targetBundleID": "test.foreground.game",
            "roles": [["role": "speed", "keys": ["W"], "durationSeconds": 1]]], succeeded: false,
            result: "Game focus returned to the original process; inspect a fresh frame and choose a new plan.",
            deferredGameInput: true)
        XCTAssertFalse(guardState.hasAction, "A local focus wait is not delivered gameplay")
        guardState.markReportsPresented()
        XCTAssertEqual(guardState.finalDecision(), .allow, "A transient deferral must not add a permanent game failure")
    }

    func testRealGameFailureSurvivesDeferredStatusAndNeutralReportsUntilACompletedNativeLeaseIsPresented() {
        var guardState = AgentExecutionGuard(request: "Нажми W в игре один раз", requiresAction: true)
        let arguments: [String: Any] = ["action": "perform", "targetBundleID": "test.foreground.game",
            "roles": [["role": "speed", "keys": ["W"], "durationSeconds": 1]]]
        let failure = "Native game plan rejected: unsupported control arguments."
        guardState.record(tool: "game_input", arguments: arguments, succeeded: false, result: failure)
        assertContinues(guardState.finalDecision(), containing: failure)
        guardState.record(tool: "game_input", arguments: arguments, succeeded: false,
            result: "Focus returned; no input lease completed.", deferredGameInput: true)
        guardState.record(tool: "game_input", arguments: ["action": "status"], succeeded: true,
            result: #"{"status":"idle","scope":"input_lease","heldKeys":[]}"#)
        guardState.record(tool: "read_screen", arguments: [:], succeeded: true, result: "Fresh game frame attached.")
        guardState.record(tool: "game_input", arguments: arguments, succeeded: true,
            result: #"{"status":"completed","scope":"input_lease","keyDownCount":0,"controlledSeconds":0,"heldKeys":[]}"#)
        guardState.markReportsPresented()
        XCTAssertFalse(guardState.hasAction, "Neither observation nor a neutral lease delivered control")
        assertContinues(guardState.finalDecision(), containing: failure)
        guardState.record(tool: "game_input", arguments: arguments, succeeded: true,
            result: #"{"status":"completed","scope":"input_lease","targetBundleID":"test.foreground.game","keyDownCount":1,"controlledSeconds":0.4,"elapsedSeconds":0.4,"heldKeys":[],"requiresObservation":true,"taskComplete":false}"#)
        XCTAssertTrue(guardState.hasAction)
        assertContinues(guardState.finalDecision())
        guardState.markReportsPresented()
        XCTAssertEqual(guardState.finalDecision(), .allow, "The real completed lease clears only its matching failure after presentation")
    }

    func testFailedLaunchIsNotResolvedBySuccessfulSearchPointingOrPresentedReports() {
        var guardState = AgentExecutionGuard(request: launchRequest)
        guardState.record(tool: "desktop_action", arguments: ["action": "open_app", "name": "com.example.motorquast.mac"],
                          succeeded: false, result: failedLaunch)
        guardState.record(tool: "app_action", arguments: ["action": "search", "query": "Motor Coast"],
                          succeeded: true, result: #"{"candidates":[{"name":"MotorCoast","bundleID":"app.zanderrroff.motorcoast.mac"}]}"#)
        guardState.record(tool: "desktop_action", arguments: ["action": "point", "x": 10, "y": 20],
                          succeeded: true, result: "Pointed to the visible game icon without clicking.")
        guardState.markReportsPresented()
        XCTAssertTrue(guardState.needsLaunch)
        assertContinues(guardState.finalDecision(), containing: failedLaunch)
    }

    func testMatchedLaunchResolvesItsFailureOnlyAfterNativeReportIsPresented() {
        var guardState = AgentExecutionGuard(request: launchRequest)
        guardState.record(tool: "app_action", arguments: ["action": "launch", "query": "Motor Coast"],
                          succeeded: false, result: failedLaunch)
        guardState.markReportsPresented()
        assertContinues(guardState.finalDecision(), containing: failedLaunch)
        guardState.record(tool: "app_action", arguments: ["action": "launch", "query": "Motor Coast"],
                          succeeded: true, result: launched)
        XCTAssertTrue(guardState.hasAction)
        XCTAssertFalse(guardState.needsLaunch)
        assertContinues(guardState.finalDecision())
        guardState.markReportsPresented()
        XCTAssertEqual(guardState.finalDecision(), .allow)
        XCTAssertTrue(guardState.finishToolRound())
    }

    func testActualWrongApplicationCannotSatisfyTheTargetEvenWhenQueryClaimsMotorCoast() {
        var guardState = AgentExecutionGuard(request: launchRequest)
        guardState.record(tool: "app_action", arguments: ["action": "launch", "query": "Motor Coast"],
                          succeeded: false, result: failedLaunch)
        let wrongReceipt = #"{"status":"launched","application":{"name":"Safari","bundleID":"com.apple.Safari","processID":812}}"#
        guardState.record(tool: "app_action", arguments: ["action": "launch", "query": "Motor Coast"],
                          succeeded: true, result: wrongReceipt)
        guardState.markReportsPresented()
        XCTAssertFalse(guardState.hasAction)
        XCTAssertTrue(guardState.needsLaunch)
        assertContinues(guardState.finalDecision(), containing: "does not match")
        guardState.record(tool: "app_action", arguments: ["action": "launch", "query": "Motor Coast"],
                          succeeded: true, result: launched)
        guardState.markReportsPresented()
        XCTAssertEqual(guardState.finalDecision(), .allow)
    }

    func testNoSuccessfulActionGetsExactlyTwoContinuationsThenAConcreteBlockedDecision() {
        for request in [launchRequest, "Нажми кнопку сохранения"] {
            var guardState = AgentExecutionGuard(request: request)
            guardState.record(tool: "read_ui", arguments: [:], succeeded: true, result: "A button is visible.")
            guardState.record(tool: "task_state", arguments: ["action": "status"], succeeded: true, result: "Plan only.")
            guardState.markReportsPresented()
            XCTAssertTrue(guardState.requiresAction, request)
            XCTAssertFalse(guardState.hasAction, request)
            assertContinues(guardState.finalDecision())
            assertContinues(guardState.finalDecision())
            guard case .blocked(let reason) = guardState.finalDecision() else {
                XCTFail("A status-only loop must stop as unfinished: \(request)")
                continue
            }
            XCTAssertTrue(reason.contains("No successful result was verified"), reason)
        }
    }

    func testFailedActionRemainsTheBlockedReasonAfterContinuationBudgetRunsOut() {
        var guardState = AgentExecutionGuard(request: launchRequest)
        guardState.record(tool: "app_action", arguments: ["action": "launch", "query": "Motor Coast"],
                          succeeded: false, result: failedLaunch)
        assertContinues(guardState.finalDecision())
        assertContinues(guardState.finalDecision())
        XCTAssertEqual(guardState.finalDecision(), .blocked(failedLaunch))
    }

    func testNativeAmbiguityAllowsAQuestionAndDeclinedConfirmationAllowsStoppingWithoutForcedLaunch() {
        var ambiguous = AgentExecutionGuard(request: "Open Sketch Pad")
        ambiguous.record(tool: "app_action", arguments: ["action": "launch", "query": "Sketch Pad"], succeeded: false,
                         result: #"{"status":"ambiguous","exactMatchCount":2}"#)
        ambiguous.recordNativeAmbiguity()
        XCTAssertFalse(ambiguous.hasAction)
        XCTAssertFalse(ambiguous.needsLaunch)
        XCTAssertEqual(ambiguous.finalDecision(), .allow)

        var declined = AgentExecutionGuard(request: launchRequest)
        declined.record(tool: "request_confirmation", arguments: ["reason": "Launch this application?"],
                        succeeded: false, result: "The user declined.")
        XCTAssertFalse(declined.hasAction)
        XCTAssertFalse(declined.needsLaunch)
        XCTAssertEqual(declined.finalDecision(), .allow)
    }

    func testVisualLaunchRequiresMatchingForegroundProcess() {
        var state = AgentExecutionGuard(request: "Open SpinBoard")
        XCTAssertFalse(state.shouldTryVisualLaunch)
        XCTAssertTrue(state.finishToolRound())
        XCTAssertTrue(state.finishToolRound())
        XCTAssertTrue(state.shouldTryVisualLaunch)
        XCTAssertFalse(state.recordForeground(name: "Board", bundleID: "fixture.board", pid: 77, fileName: nil))
        XCTAssertFalse(state.recordForeground(name: "SpinBoard", bundleID: "fixture.spin", pid: 0, fileName: nil))
        XCTAssertTrue(state.needsLaunch)
        XCTAssertTrue(state.recordForeground(name: "Localized title", bundleID: "fixture.spin", pid: 77, fileName: "SpinBoard"))
        state.markReportsPresented()
        XCTAssertEqual(state.finalDecision(), .allow)
    }

    func testReadOnlyLaunchPreparationStopsOnTheFifthRoundWithoutClaimingProgress() {
        var guardState = AgentExecutionGuard(request: launchRequest)
        var allowed: [Bool] = []
        for _ in 1...5 {
            guardState.record(tool: "app_action", arguments: ["action": "search", "query": "Motor Coast"],
                              succeeded: true, result: "Factual app candidates, no application was launched.")
            guardState.record(tool: "read_ui", arguments: [:], succeeded: true, result: "Current native controls.")
            guardState.markReportsPresented()
            allowed.append(guardState.finishToolRound())
        }
        XCTAssertEqual(allowed, [true, true, true, true, false])
        XCTAssertFalse(guardState.hasAction)
        XCTAssertTrue(guardState.needsLaunch)
    }

    func testSuccessfulPointingCannotReplenishFailedLaunchPreparationOrFinalReminders() {
        var guardState = AgentExecutionGuard(request: launchRequest)
        guardState.record(tool: "app_action", arguments: ["action": "launch", "query": "Motor Coast"],
                          succeeded: false, result: failedLaunch)
        var allowed: [Bool] = []
        for round in 1...5 {
            guardState.record(tool: "app_action", arguments: ["action": "search", "query": "Motor Coast"],
                              succeeded: true, result: "The same installed application candidate is available.")
            guardState.record(tool: "desktop_action", arguments: ["action": "point", "x": 10, "y": 20],
                              succeeded: true, result: "Pointed at the icon; no launch was performed.")
            guardState.markReportsPresented()
            allowed.append(guardState.finishToolRound())
            if round <= 2 {
                assertContinues(guardState.finalDecision(), containing: failedLaunch)
            } else {
                XCTAssertEqual(guardState.finalDecision(), .blocked(failedLaunch))
            }
            XCTAssertTrue(guardState.needsLaunch)
        }
        XCTAssertEqual(allowed, [true, true, true, true, false],
                       "Unrelated successful visual actions must not reset launch discovery's paid-round bound")
    }

    func testNoisySpokenApplicationLaunchIsRecognizedWithoutAnInventedBundleID() {
        let request = "Короче, запусти игру Мотор Кваст"
        let guardState = AgentExecutionGuard(request: request)
        XCTAssertTrue(AgentExecutionGuard.requestsAction(request))
        XCTAssertTrue(AgentExecutionGuard.isLaunchRequest(request))
        XCTAssertTrue(guardState.requiresAction)
        XCTAssertTrue(guardState.isLaunchTask)
        XCTAssertTrue(guardState.needsLaunch)
    }

    func testSitesFoldersSettingsDocumentsInstructionsAndNegationNeverForceApplicationLaunch() {
        for request in [
            "Открой сайт example.com", "Open https://example.com", "Open a web page",
            "Открой папку Downloads", "Open the Downloads folder", "Открой настройки звука", "Open System Settings",
            "Открой документ отчет.pdf", "Open report.docx", "Open a new window",
            "Как открыть Motor Coast?", "Explain how to launch Motor Coast",
            "Напиши инструкцию, как запустить Motor Coast", "Не нужно открывать Safari", "Do not launch Motor Coast"
        ] {
            let guardState = AgentExecutionGuard(request: request)
            XCTAssertFalse(AgentExecutionGuard.isLaunchRequest(request), request)
            XCTAssertFalse(guardState.isLaunchTask, request)
            XCTAssertFalse(guardState.needsLaunch, request)
        }
    }

    func testAnyFollowupInheritsOnlyTheMostRecentSubstantiveAction() {
        let earlier = "Нарисуй императора"
        XCTAssertEqual(AgentExecutionGuard.objective(request: "любой", previousRequests: [earlier, launchRequest, "да", "go ahead"]),
                       launchRequest)
        XCTAssertEqual(AgentExecutionGuard.objective(request: "ЛЮБОЙ!", previousRequests: [launchRequest]), launchRequest)
        XCTAssertEqual(AgentExecutionGuard.objective(request: "any", previousRequests: [launchRequest, earlier]), earlier)
        for unrelated in ["Расскажи о погоде", "Какая сегодня дата?", "Привет", "Давай поговорим о книгах"] {
            XCTAssertEqual(AgentExecutionGuard.objective(request: "любой", previousRequests: [launchRequest, unrelated]),
                           "любой", unrelated)
        }
        let newTopic = "Расскажи о погоде"
        XCTAssertEqual(AgentExecutionGuard.objective(request: newTopic, previousRequests: [launchRequest]), newTopic)
        XCTAssertEqual(AgentExecutionGuard.objective(request: "любой", previousRequests: []), "любой")
    }

    func testCompoundLaunchAndGameplayBelongToGameContinuationRatherThanForcedSimpleLaunch() {
        for request in ["Открой Motor Coast и поиграй три часа", "Launch Motor Coast and play for 30 seconds"] {
            XCTAssertTrue(GameTaskContinuationPolicy(userRequest: request).requiresContinuation, request)
            let guardState = AgentExecutionGuard(request: request)
            XCTAssertTrue(guardState.requiresAction, request)
            XCTAssertFalse(guardState.isLaunchTask, request)
            XCTAssertFalse(guardState.needsLaunch, request)
        }
    }
}
