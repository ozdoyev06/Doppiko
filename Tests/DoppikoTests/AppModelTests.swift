import XCTest
@testable import Doppiko

final class AppModelTests: XCTestCase {
    @MainActor
    func testRepeatedGameContinuationKeepsOriginalObjectiveButNotAcrossUnrelatedWork() {
        XCTAssertTrue(AppModel.gameObjective("продолжай", previousRequests: ["Играй в Motor Coast", "продолжай", "continue"]).contains("Играй в Motor Coast"))
        XCTAssertEqual(AppModel.gameObjective("continue", previousRequests: ["Играй в Motor Coast", "What is two plus two?", "continue"]), "continue")
    }

    @MainActor func testOriginalArtworkGetsACanvasWithoutChangingScreenAnnotationIntent() {
        XCTAssertTrue(AppModel.requestCreatesDrawing("любой детский красивый рисунок"))
        XCTAssertTrue(AppModel.requestCreatesDrawing("Нарисуй домик и солнце"))
        XCTAssertTrue(AppModel.requestCreatesDrawing("Draw a picture of a red circle."))
        XCTAssertTrue(AppModel.requestCreatesDrawing("Create an original artwork of a circle."))
        XCTAssertTrue(AppModel.requestCreatesDrawing("Нарисуй картину с кругом"))
        XCTAssertFalse(AppModel.requestCreatesDrawing("Draw a circle on this picture."))
        XCTAssertFalse(AppModel.requestCreatesDrawing("Обведи иконку на экране"))
        XCTAssertFalse(AppModel.requestCreatesDrawing("Нарисуй стрелку на обоях"))
        XCTAssertFalse(AppModel.requestCreatesDrawing("Как нарисовать красивый рисунок?"))
        XCTAssertFalse(AppModel.requestCreatesDrawing("Худопика, короче, я хочу, чтобы ты нарисовал на рабочем столе императора."))
        XCTAssertFalse(AppModel.requestCreatesDrawing("Нарисуй портрет прямо на экране"))
        XCTAssertTrue(AppModel.requestCreatesDrawing("Нарисуй императора по образцу на экране"))
        XCTAssertTrue(AppModel.requestCreatesDrawing("Нарисуй императора в отдельном окне на экране"))
    }
    @MainActor func testVisualMarksNeverActivateAnUnrelatedApplication() {
        XCTAssertFalse(AppModel.actionNeedsApplicationFocus(["action":"draw","shape":"circle"]))
        XCTAssertFalse(AppModel.actionNeedsApplicationFocus(["action":"point","x":100,"y":100,"text":"First object"]))
        XCTAssertFalse(AppModel.actionNeedsApplicationFocus(["action":"batch","actions":[["action":"draw"],["action":"move"]]]))
        XCTAssertTrue(AppModel.actionNeedsApplicationFocus(["action":"key","keys":["CMD","L"]]))
        XCTAssertTrue(AppModel.actionNeedsApplicationFocus(["action":"click","x":100,"y":100]))
        XCTAssertTrue(AppModel.actionNeedsApplicationFocus(["action":"batch","actions":[["action":"click","click_method":"application"]]]))
        XCTAssertTrue(AppModel.actionNeedsApplicationFocus(["action":"batch","actions":[["action":"type","text":"hello"]]]))
        XCTAssertTrue(AppModel.requestNeedsScreen("Что изображено на моих обоях?"))
    }
    @MainActor func testOfflineVoicePreviewCannotStartAudioOrNetwork() async throws {
        let model = AppModel(persistenceEnabled:false, networkEnabled:false)
        model.previewVoice()
        XCTAssertEqual(model.mode,.idle)
        XCTAssertNotNil(model.lastError)
        try await Task.sleep(nanoseconds:30_000_000)
        XCTAssertEqual(model.mode,.idle)
    }
    @MainActor func testComputerAndGestureRequestsDoNotSilentlyBecomeTextOnly() {
        XCTAssertFalse(AppModel.requestNeedsScreen("ты кто"))
        XCTAssertFalse(AppModel.requestNeedsScreen("Привет"))
        XCTAssertTrue(AppModel.requestNeedsScreen("Зайди в Safari и найди профиль"))
        XCTAssertTrue(AppModel.requestNeedsScreen("Что это рядом с курсором?"))
        XCTAssertTrue(AppModel.requestNeedsScreen("Доппико, открой калькулятор"))
        XCTAssertTrue(AppModel.requestNeedsScreen("Что я обвёл курсором?"))
        XCTAssertTrue(AppModel.requestNeedsScreen("Look at the icon I circled"))
        XCTAssertFalse(AppModel.requestNeedsScreen("Сколько будет два плюс два?"))
    }
    @MainActor func testWebSearchDoesNotRequireDesktopCaptureButVisualSearchStillDoes() {
        XCTAssertFalse(AppModel.requestNeedsScreen("Find current information online."))
        XCTAssertFalse(AppModel.requestNeedsScreen("Search for the latest transport prices."))
        XCTAssertFalse(AppModel.requestNeedsScreen("Найди актуальные новости в интернете."))
        XCTAssertTrue(AppModel.requestNeedsScreen("Find the icon I circled on my screen."))
        XCTAssertTrue(AppModel.requestNeedsScreen("Search in Safari and click the first result."))
        XCTAssertTrue(AppModel.requestNeedsScreen("Найди иконку, которую я обвёл."))
    }
    @MainActor func testTestModeCannotMakeNetworkCallsOrReturnCannedAnswers() async throws {
        let model = AppModel(persistenceEnabled:false)
        model.send("Спасибо")
        try await Task.sleep(nanoseconds:50_000_000)
        XCTAssertEqual(model.mode,.idle)
        XCTAssertEqual(model.messages.filter {$0.role == .assistant}.count,1)
        XCTAssertNotNil(model.lastError)
    }
    @MainActor func testCancellationCannotAppendLateReply() async throws {
        let model = AppModel(persistenceEnabled:false)
        model.send("Первый вопрос")
        model.stop()
        let messages = model.messages
        try await Task.sleep(nanoseconds:50_000_000)
        XCTAssertEqual(model.messages,messages)
        XCTAssertEqual(model.mode,.idle)
    }
    @MainActor func testHistorySurvivesRelaunchWithoutExternalCalls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("history.json")
        let suite = "DoppikoTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { try? FileManager.default.removeItem(at:root); defaults.removePersistentDomain(forName:suite) }
        let model = AppModel(storageURL:url,userDefaults:defaults,networkEnabled:false)
        model.send("Запомни название проекта")
        model.stop()
        XCTAssertEqual(model.sessions.count,1)
        let restored = AppModel(storageURL:url,userDefaults:defaults,networkEnabled:false)
        XCTAssertEqual(restored.sessions.count,1)
        restored.openSession(restored.sessions[0])
        XCTAssertTrue(restored.messages.contains {$0.text == "Запомни название проекта"})
        restored.clearHistory()
        XCTAssertEqual(AppModel(storageURL:url,userDefaults:defaults,networkEnabled:false).sessions.count,0)
    }
    @MainActor func testNewConversationCancelsPendingWork() async throws {
        let model = AppModel(persistenceEnabled:false)
        model.send("Вопрос")
        model.newConversation()
        try await Task.sleep(nanoseconds:50_000_000)
        XCTAssertEqual(model.mode,.idle)
        XCTAssertEqual(model.messages.count,1)
        XCTAssertFalse(model.messages.contains {$0.role == .user})
    }
}
