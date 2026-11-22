import AppKit
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Doppiko

final class ScreenRequestIntegrationTests: XCTestCase {
    private func computerReply(_ id: String, actions: [[String: Any]], checks: [[String: Any]] = []) -> [String: Any] {
        ["id": "resp_" + id, "status": "completed", "usage": ["input_tokens": 100, "output_tokens": 10],
         "output": [["type": "computer_call", "id": "cu_" + id, "call_id": id,
                     "status": "completed", "actions": actions, "pending_safety_checks": checks]]]
    }

    @MainActor
    func testUserIndicatingFirstObjectDuringAnInflightRequestDiscardsTheStaleClick() async throws {
        let old = try makeSnapshot(), fresh = try makeSnapshot(red: 0.7)
        var captures = 0, clicks: [Int] = []
        let wrong = toolCall("desktop_action", ["action": "click", "x": 9, "y": 12])
        let corrected = toolCall("desktop_action", ["action": "click", "x": 42, "y": 12])
        try await withModel(replies: [wrong, corrected, answer("Selected the indicated item.")], capture: { _ in
            captures += 1
            return captures == 1 ? old : fresh
        }, desktopAction: { action, _ in
            clicks.append(action["x"] as? Int ?? -1)
            return "Selected the indicated item."
        }) { model in
            model.computerEnabled = true
            let held = expectation(description: "Planning against initial screen")
            ScreenFixtureProtocol.holdNextResponse { held.fulfill() }
            model.send("Click the item I am indicating on screen.", showConversation: false, inputOrigin: .voice)
            await fulfillment(of: [held], timeout: 2)
            model.rememberPointedObject(.init(kind: .hover, time: Date(), displayID: 1, area: .zero, label: "Moved target", jpeg: fresh.jpegData))
            ScreenFixtureProtocol.releaseHeldResponse()
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(clicks, [42])
            let requests = ScreenFixtureProtocol.requests
            XCTAssertGreaterThanOrEqual(requests.count, 2)
            if requests.count > 1 {
                XCTAssertTrue(imageURLs(requests[1]).contains(fresh.dataURL))
                XCTAssertFalse(imageURLs(requests[1]).contains(old.dataURL))
            }
        }
    }

    @MainActor
    func testEarlierPointedObjectsCanBePagedInLaterTurnWithoutReplacingLivePixelsOrLeakingIntoNewChat() async throws {
        let earlier = try makeSnapshot(red: 0.8), live = try makeSnapshot(red: 0.1)
        let replies = [answer("Запомнил."), toolCall("read_pointing", ["first": 10]), answer("Вижу десятый объект."), answer("Новый разговор.")]
        try await withModel(replies: replies, capture: { _ in live }) { model in
            model.computerEnabled = true
            model.send("Запомни эти объекты на экране", showConversation: false, inputOrigin: .voice)
            for i in 1...14 {
                model.rememberPointedObject(.init(kind: .hover, time: Date(), displayID: 1, area: .zero,
                    label: "Fixture object " + String(i), jpeg: earlier.jpegData))
            }
            await finish(model)
            model.send("Что я показывал десятым на экране?", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            let bodies = ScreenFixtureProtocol.requests
            guard bodies.count == 3 else { return XCTFail("Expected initial answer, memory lookup and grounded answer") }
            let final = try XCTUnwrap(bodies.last)
            let messages = try XCTUnwrap(final["input"] as? [[String: Any]])
            let parts = messages.compactMap { $0["content"] as? [[String: Any]] }.flatMap { $0 }
            XCTAssertTrue(parts.contains { ($0["text"] as? String)?.contains("#10 hover · Fixture object 10") == true })
            XCTAssertTrue(parts.contains { $0["image_url"] as? String == live.dataURL })
            XCTAssertTrue(parts.contains { $0["type"] as? String == "input_image" && $0["image_url"] as? String != live.dataURL })
            XCTAssertFalse((final["tools"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "computer" })
            model.newConversation(showCompanion: false)
            model.send("Что видно на экране?", showConversation: false)
            await finish(model)
            let empty = try XCTUnwrap(ScreenFixtureProtocol.requests.last)
            XCTAssertFalse((empty["tools"] as? [[String: Any]] ?? []).contains { $0["name"] as? String == "read_pointing" })
        }
    }

    @MainActor
    func testChangedGuideReplansFromFreshPixelsAndRemembersTheCompletedSubject() async throws {
        let before = try makeSnapshot(), after = try makeSnapshot(red: 0.78)
        var captures = 0, attempted: [DesktopSnapshot] = []
        let first = ["action": "point", "x": 12, "y": 20, "say": "Первая башня."] as [String: Any]
        let next = ["action": "point", "x": 46, "y": 22, "say": "Вторая башня."] as [String: Any]
        try await withModel(replies: [toolCall("desktop_action", first), toolCall("desktop_action", next), answer("Показал обе башни.")],
            capture: { _ in captures += 1; return captures == 1 ? before : after },
            desktopAction: { _, frame in
                attempted.append(frame)
                if attempted.count == 1 { throw GuideSceneChanged(completed: ["Первая башня."], pending: ["Вторая башня"]) }
                return "Presented the second building on the fresh screen."
            }) { model in
                model.computerEnabled = true
                model.send("Покажи курсором две башни на фото", showConversation: false)
                await finish(model)
                XCTAssertNil(model.lastError)
                XCTAssertEqual(attempted.map(\.dataURL), [before.dataURL, after.dataURL])
                let requests = ScreenFixtureProtocol.requests
                XCTAssertGreaterThanOrEqual(requests.count, 2)
                guard requests.count >= 2 else { return }
                let input = try XCTUnwrap(requests[1]["input"] as? [[String: Any]])
                let content = input.compactMap { $0["content"] as? [[String: Any]] }.flatMap { $0 }
                let hint = content.compactMap { $0["text"] as? String }.joined(separator: " ")
                XCTAssertTrue(hint.contains("Первая башня."))
                XCTAssertTrue(hint.contains("Вторая башня"))
                XCTAssertTrue(content.contains { $0["image_url"] as? String == after.dataURL })
            }
    }

    @MainActor
    func testChartAnnotationCanZoomWithComputerBeforeMarkingFreshPixels() async throws {
        let before = try makeSnapshot(), context = try makeSnapshot(red: 0.4), after = try makeSnapshot(red: 0.7)
        var captures = 0, performed: [[String: Any]] = []
        try await withModel(replies: [computerReply("chart_out", actions: [
            ["type": "scroll", "x": 20, "y": 15, "scroll_y": 120, "scroll_x": 0]]),
            computerReply("chart_in", actions: [
            ["type": "scroll", "x": 20, "y": 15, "scroll_y": -100, "scroll_x": 0, "keys": ["CTRL"]]]),
            toolCall("desktop_action", ["action": "draw", "shape": "circle", "x": 20, "y": 15, "width": 20, "height": 15]),
            answer("Отметил видимый паттерн.")], capture: { _ in
                captures += 1; return captures == 1 ? before : captures == 2 ? context : after
            }, desktopAction: { args, snapshot in
                performed.append(args)
                if performed.count == 2 { XCTAssertEqual(snapshot.dataURL, context.dataURL) }
                if args["action"] as? String == "draw" { XCTAssertEqual(snapshot.dataURL, after.dataURL) }
                return "Action completed."
            }) { model in
                model.computerEnabled = true
                model.send("Покажи курсором паттерны на рынке", showConversation: false)
                await finish(model)
                XCTAssertNil(model.lastError)
                XCTAssertEqual(performed.count, 3)
                guard performed.count == 3 else { return }
                XCTAssertEqual(performed[0]["delta_y"] as? Int, 120)
                XCTAssertEqual(performed[1]["delta_y"] as? Int, -100)
                XCTAssertEqual(performed[1]["keys"] as? [String], ["CTRL"])
                XCTAssertGreaterThanOrEqual(captures, 4)
                for request in ScreenFixtureProtocol.requests {
                    XCTAssertTrue((request["tools"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "computer" })
                    XCTAssertFalse(toolNames(request).contains("web_action"))
                }
            }
    }

    @MainActor
    func testVoiceComputerRequestKeepsBothGestureRegionsButOnlyOneCurrentImage() async throws {
        var original = try makeSnapshot()
        original.gestureRegions = [
            .init(bounds: CGRect(x: 4, y: 5, width: 14, height: 12), samples: [], startedAt: 1, endedAt: 2),
            .init(bounds: CGRect(x: 38, y: 20, width: 18, height: 14), samples: [], startedAt: 3, endedAt: 4)
        ]
        original.focusImages = [
            .init(data: original.jpegData, region: CGRect(x: 2, y: 3, width: 20, height: 18), objectIndices: [1]),
            .init(data: original.jpegData, region: CGRect(x: 34, y: 18, width: 26, height: 20), objectIndices: [2])
        ]
        let fresh = try makeSnapshot(red: 0.8)
        var captures = 0
        try await withModel(replies: [readScreenCall(), answer("Compared both objects")], capture: { _ in
            captures += 1; return captures == 1 ? original : fresh
        }, desktopAction: { _, _ in XCTFail("Read-only comparison must not inject input"); return "unused" }) { model in
            model.computerEnabled = true
            model.send("Compare both objects I circled on screen.", showConversation: false, inputOrigin: .voice)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 2)
            for (index, request) in ScreenFixtureProtocol.requests.enumerated() {
                XCTAssertEqual(imageURLs(request), [index == 0 ? original.dataURL : fresh.dataURL])
                let items = request["input"] as? [[String: Any]] ?? []
                let text = items.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                    .compactMap { $0["text"] as? String }.joined(separator: "\n")
                XCTAssertTrue(text.contains("Object 1: CLOSED LOOP"))
                XCTAssertTrue(text.contains("Object 2: CLOSED LOOP"))
                XCTAssertTrue((request["tools"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "computer" })
            }
        }
    }

    @MainActor
    func testFreshCorrectionFrameFollowsAnOlderClosedComputerPair() async throws {
        let initial = try makeSnapshot(red: 0.1), postAction = try makeSnapshot(red: 0.4), correction = try makeSnapshot(red: 0.9)
        var captures = 0
        try await withModel(replies: [computerReply("ordered_frame", actions: [["type": "click", "x": 20, "y": 15]]),
                                     answer("Сейчас проверю результат."), answer("Проверено.")], capture: { _ in
            captures += 1
            return captures == 1 ? initial : captures == 2 ? postAction : correction
        }, desktopAction: { _, _ in "Click completed." }) { model in
            model.computerEnabled = true
            model.send("Нажми кнопку Verify", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 3)
            guard requests.count == 3 else { return }
            let items = try XCTUnwrap(requests[2]["input"] as? [[String: Any]])
            let receipt = try XCTUnwrap(items.first { $0["type"] as? String == "computer_call_output" })
            XCTAssertEqual(receipt["call_id"] as? String, "ordered_frame")
            XCTAssertEqual((receipt["output"] as? [String: Any])?["image_url"] as? String, correction.dataURL)
            XCTAssertTrue(imageURLs(requests[2]).isEmpty, "The fresh frame belongs in the receipt, never a second image")
            XCTAssertEqual(model.messages.last?.text, "Проверено.")
        }
    }

    @MainActor
    func testBadAttachmentStepReplansWithoutRepeatingAnEarlierActionOrRunningItsValidSibling() async throws {
        let frame = try makeSnapshot()
        var effects: [String] = []
        let prepared = toolCall("desktop_action", ["action": "copy_screenshot", "x": 2, "y": 2, "width": 12, "height": 8])
        var broken = computerReply("rejected", actions: [["type": "click", "button": "left", "x": 10, "y": 10]])
        var items = try XCTUnwrap(broken["output"] as? [[String: Any]])
        items.append(["type": "function_call", "name": "desktop_action", "call_id": "broken_args", "arguments": "{"])
        broken["output"] = items
        let corrected = computerReply("fixed", actions: [["type": "click", "button": "left", "x": 22, "y": 15]])
        try await withModel(replies: [prepared, broken, corrected, answer("Готово.")], capture: { _ in frame },
            desktopAction: { action, _ in
                if action["action"] as? String == "copy_screenshot" { effects.append("copy") }
                else if let x = action["x"] as? Int { effects.append("click " + String(x)) }
                return "Fixture action recorded."
            }) { model in
                model.computerEnabled = true
                model.send("Вставь изображение в тестовое окно и нажми кнопку проверки", showConversation: false)
                await finish(model)
                XCTAssertNil(model.lastError)
                XCTAssertEqual(effects, ["copy", "click 22"])
                let requests = ScreenFixtureProtocol.requests
                XCTAssertEqual(requests.count, 4)
                guard requests.count == 4 else { return }
                XCTAssertEqual(requests[1]["input"] as? NSArray, requests[2]["input"] as? NSArray)
                let continued = String(describing: requests[3]["input"])
                XCTAssertTrue(continued.contains("fixed"))
                XCTAssertFalse(continued.contains("broken_args"))
            }
    }

    @MainActor
    func testMixedComputerAndFunctionCallsAreRejectedBeforeAnyNativeSideEffect() async throws {
        let snapshot = try makeSnapshot()
        var mixed = computerReply("mixed_computer", actions: [["type": "click", "x": 20, "y": 15]])
        var output = try XCTUnwrap(mixed["output"] as? [[String: Any]])
        output.insert(["type": "function_call", "name": "desktop_action", "call_id": "before_computer",
                       "arguments": "{\"action\":\"click\",\"x\":20,\"y\":15}"], at: 0)
        mixed["output"] = output
        var actions = 0
        try await withModel(replies: [mixed], capture: { _ in snapshot }, desktopAction: { _, _ in
            actions += 1; return "Must not execute."
        }) { model in
            model.computerEnabled = true
            model.send("Нажми кнопку Verify", showConversation: false)
            await finish(model)
            XCTAssertNotNil(model.lastError)
            XCTAssertEqual(actions, 0)
            XCTAssertEqual(model.completedActions, 0)
        }
    }

    @MainActor
    func testBuiltinComputerExecutesNativeActionThenReturnsFreshScreenshotWithOriginalCallID() async throws {
        let before = try makeSnapshot(), after = try makeSnapshot(red: 0.8)
        var changed = false, actions: [[String: Any]] = []
        try await withModel(replies: [computerReply("native_click", actions: [["type": "click", "button": "left", "x": 20, "y": 15]]), answer("Нажато.")],
                            capture: { _ in changed ? after : before }, desktopAction: { args, _ in
            actions.append(args); changed = true; return "Owned native click completed."
        }) { model in
            model.computerEnabled = true
            model.send("Нажми кнопку Verify", showConversation: false, inputOrigin: .voice)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Нажато.")
            XCTAssertEqual(actions.count, 1)
            XCTAssertEqual(actions.first?["action"] as? String, "click")
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 2)
            guard requests.count == 2 else { return }
            XCTAssertTrue((requests[0]["tools"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "computer" })
            let input = try XCTUnwrap(requests[1]["input"] as? [[String: Any]])
            let call = try XCTUnwrap(input.first { $0["type"] as? String == "computer_call" })
            let output = try XCTUnwrap(input.first { $0["type"] as? String == "computer_call_output" })
            XCTAssertEqual(call["call_id"] as? String, "native_click")
            XCTAssertEqual(output["call_id"] as? String, "native_click")
            let screenshot = try XCTUnwrap(output["output"] as? [String: Any])
            XCTAssertEqual(screenshot["type"] as? String, "computer_screenshot")
            XCTAssertEqual(screenshot["image_url"] as? String, after.dataURL)
            XCTAssertNotEqual(screenshot["image_url"] as? String, before.dataURL)
            XCTAssertEqual(screenshot["detail"] as? String, "original")
            XCTAssertTrue(imageURLs(requests[1]).isEmpty, "The protocol output carries the image once")
            XCTAssertEqual(requests[1]["store"] as? Bool, false)
        }
    }

    @MainActor
    func testComputerInputWithoutAFrameIsDeferredUntilARealScreenshotExists() async throws {
        let snapshot = try makeSnapshot()
        var actions = 0
        let click: [[String: Any]] = [["type": "click", "button": "left", "x": 20, "y": 15]]
        try await withModel(replies: [computerReply("before_frame", actions: click), computerReply("after_frame", actions: click), answer("Verified.")],
                            capture: { _ in snapshot }, desktopAction: { _, _ in
            actions += 1; return "Native click completed."
        }) { model in
            model.computerEnabled = true
            model.send("Выбери Verify", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(actions, 1, "The first call must not click blindly")
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 3)
            guard requests.count == 3 else { return }
            XCTAssertTrue(imageURLs(requests[0]).isEmpty)
            let second = try XCTUnwrap(requests[1]["input"] as? [[String: Any]])
            XCTAssertEqual(second.first { $0["type"] as? String == "computer_call_output" }?["call_id"] as? String, "before_frame")
            let text = String(decoding: try JSONSerialization.data(withJSONObject: second), as: UTF8.self)
            XCTAssertTrue(text.contains("No action was performed"))
            XCTAssertEqual(model.messages.last?.text, "Verified.")
        }
    }

    @MainActor
    func testComputerSafetyCheckWaitsForApprovalAndDenialSendsNoInput() async throws {
        let snapshot = try makeSnapshot()
        var actions = 0
        try await withModel(replies: [computerReply("needs_approval", actions: [["type": "click", "x": 20, "y": 15]],
            checks: [["id": "check_owned", "code": "test_confirmation", "message": "Confirm the owned fixture action?"]])],
                            capture: { _ in snapshot }, desktopAction: { _, _ in
            actions += 1; return "Must not execute."
        }) { model in
            model.computerEnabled = true
            model.send("Нажми кнопку Verify", showConversation: false)
            let deadline = Date().addingTimeInterval(3)
            while model.pendingApproval == nil, model.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(model.pendingApproval?.contains("Confirm the owned fixture") == true)
            XCTAssertEqual(actions, 0)
            model.rejectPendingAction()
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(actions, 0)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
            XCTAssertFalse(model.isBusy)
        }
    }

    @MainActor
    func testVoiceGreetingDoesNotResumeAnEarlierScreenTaskOrAcceptAToolPromise() async throws {
        let snapshot = try makeSnapshot()
        let promise = "Принял. Сейчас проверю текущий экран и память (read_screen/edit_memory), вернусь с результатами и дальнейшими шагами."
        var captures = 0
        try await withModel(replies: [readScreenCall(), answer("На экране открыт прежний график TradingView."),
                                     answer(promise), answer("Привет! Слышу вас.")], capture: { _ in
            captures += 1; return snapshot
        }) { model in
            model.computerEnabled = true
            model.send("Что видно на экране?", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            captures = 0
            let previousRequests = ScreenFixtureProtocol.requests.count
            model.decisionsEnabled = true
            model.send("Привет, проверка.", showConversation: false, inputOrigin: .voice)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Привет! Слышу вас.")
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == promise })
            XCTAssertEqual(captures, 0)
            let requests = Array(ScreenFixtureProtocol.requests.dropFirst(previousRequests))
            XCTAssertEqual(requests.count, 2, "Only the rejected promise needs one bounded correction; no Decisions request")
            for request in requests {
                XCTAssertTrue(toolNames(request).isEmpty)
                XCTAssertTrue(imageURLs(request).isEmpty)
                let inputValue = try XCTUnwrap(request["input"])
                let input = String(decoding: try JSONSerialization.data(withJSONObject: inputValue), as: UTF8.self)
                XCTAssertFalse(input.contains("TradingView"))
                XCTAssertFalse(input.contains("read_screen"))
                XCTAssertFalse(input.contains("edit_memory"))
                XCTAssertEqual(request["max_output_tokens"] as? Int, 512)
            }
        }
    }

    @MainActor
    func testNativeAppLaunchWorksWithoutScreenAndRejectsAnUnexecutedPromise() async throws {
        let installed = ApplicationCandidate(name: "Motor Coast", bundleID: "app.zanderrroff.motorcoast.mac",
            url: URL(fileURLWithPath: "/Applications/Motor Coast.app"))
        var launched: [ApplicationCandidate] = []
        let applications = ApplicationAgent(catalog: { _ in [installed] }, launcher: { candidate in
            launched.append(candidate)
            return ApplicationLaunchReceipt(name: candidate.name, bundleID: candidate.bundleID,
                url: candidate.url, processID: 9001)
        })
        var captures = 0
        let promise = "Сейчас запущу игру Мотор Кваст."
        try await withModel(replies: [answer(promise),
            toolCall("app_action", ["action": "launch", "query": "Motor Coast"]), answer("Motor Coast запущен.")],
            capture: { _ in captures += 1; throw DesktopError.screenPermission }, applicationAgent: applications) { model in
            model.computerEnabled = true; model.screenEnabled = false
            model.send("Короче, запусти игру Мотор Кваст", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Motor Coast запущен.")
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == promise })
            XCTAssertEqual(launched, [installed], "Only the injected native launcher may confirm the launch")
            XCTAssertEqual(captures, 0)
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 3)
            guard requests.count == 3 else { return }
            for request in requests {
                XCTAssertTrue(toolNames(request).contains("app_action"))
                XCTAssertFalse(toolNames(request).contains("canvas_action"))
                XCTAssertFalse(toolNames(request).contains("read_screen"))
                XCTAssertFalse((request["tools"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "web_search" })
                XCTAssertTrue(imageURLs(request).isEmpty)
            }
            for request in requests.prefix(2) {
                let choice = try XCTUnwrap(request["tool_choice"] as? [String: Any])
                XCTAssertEqual(choice["type"] as? String, "function")
                XCTAssertEqual(choice["name"] as? String, "app_action")
            }
            XCTAssertNil(requests[2]["tool_choice"])
            let receipt = String(decoding: try JSONSerialization.data(withJSONObject: requests[2]), as: UTF8.self)
            XCTAssertTrue(receipt.contains(installed.bundleID))
            XCTAssertTrue(receipt.contains("9001"), "The final round must receive the native process receipt")
            XCTAssertTrue(receipt.contains("launched"))
        }
    }

    @MainActor
    func testInventedApplicationIdentityCannotFinishBeforeARealNativeLaunch() async throws {
        let installed = ApplicationCandidate(name: "Motor Coast", bundleID: "app.zanderrroff.motorcoast.mac",
            url: URL(fileURLWithPath: "/Applications/Motor Coast.app"))
        var queries: [String] = []
        var launched: [ApplicationCandidate] = []
        let applications = ApplicationAgent(catalog: { query in queries.append(query); return [installed] }, launcher: { candidate in
            launched.append(candidate)
            return ApplicationLaunchReceipt(name: candidate.name, bundleID: candidate.bundleID,
                url: candidate.url, processID: 9001)
        })
        let offer = "Игра не открылась. Могу попробовать запустить её другим способом."
        try await withModel(replies: [toolCall("app_action", ["action": "launch", "query": "com.example.motorquast.mac"]),
            answer(offer), toolCall("app_action", ["action": "launch", "query": "Motor Coast"]),
            answer("Motor Coast запущен.")], capture: { _ in
                XCTFail("Native application recovery needs no screen capture"); throw DesktopError.screenPermission
            }, applicationAgent: applications) { model in
            model.computerEnabled = true; model.screenEnabled = false
            model.send("Короче, запусти игру Мотор Кваст", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Motor Coast запущен.")
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == offer })
            XCTAssertEqual(queries, ["com.example.motorquast.mac", "Motor Coast"])
            XCTAssertEqual(launched, [installed], "A guessed bundle ID must never reach the launcher")
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 4)
            guard requests.count == 4 else { return }
            for request in requests.prefix(3) {
                let choice = try XCTUnwrap(request["tool_choice"] as? [String: Any])
                XCTAssertEqual(choice["type"] as? String, "function")
                XCTAssertEqual(choice["name"] as? String, "app_action")
            }
            let failed = String(decoding: try JSONSerialization.data(withJSONObject: requests[1]), as: UTF8.self)
            XCTAssertTrue(failed.contains("not_found"))
            XCTAssertTrue(failed.contains(installed.bundleID), "The retry must receive factual candidates from the native catalog")
            XCTAssertFalse(failed.contains("9001"), "A failed lookup must not fabricate a process receipt")
            XCTAssertNil(requests[3]["tool_choice"])
            let completed = String(decoding: try JSONSerialization.data(withJSONObject: requests[3]), as: UTF8.self)
            XCTAssertTrue(completed.contains(installed.bundleID))
            XCTAssertTrue(completed.contains("9001"))
            for request in requests { XCTAssertTrue(imageURLs(request).isEmpty) }
        }
    }

    @MainActor
    func testGameMenuProgressRequiresANewVisibleStateAfterInput() throws {
        let menu = try makeSnapshot(red: 0), play = try makeSnapshot(red: 1)
        var progress = GameSceneProgress()
        XCTAssertFalse(GameSceneProgress.changesGameUI(["action": "wait"]))
        XCTAssertTrue(GameSceneProgress.changesGameUI(["action": "batch", "actions": [["action": "click"]]]))
        XCTAssertFalse(progress.observe(before: menu, after: menu))
        XCTAssertTrue(progress.observe(before: menu, after: play))
        XCTAssertFalse(progress.observe(before: menu, after: play))
        var game = GameTaskContinuationPolicy(userRequest: "Play the game and finish the level")
        XCTAssertEqual(game.terminalDecision(objectiveVerified: true), .continueTask)
        game.recordUIChange()
        XCTAssertEqual(game.controlledSeconds, 0)
        XCTAssertEqual(game.terminalDecision(), .continueTask)
        XCTAssertEqual(game.terminalDecision(objectiveVerified: true), .allowFinal)
    }

    @MainActor
    func testRepeatedSearchUnlocksComputerAndReturnsToVerifiedLaunch() async throws {
        let frame = try makeSnapshot()
        let target = ApplicationCandidate(name: "SpinBoard", bundleID: "fixture.spin", url: URL(fileURLWithPath: "/Applications/SpinBoard.app"))
        let agent = ApplicationAgent(catalog: { _ in [target] }, launcher: { app in
            ApplicationLaunchReceipt(name: app.name, bundleID: app.bundleID, url: app.url, processID: 9001)
        })
        let search = toolCall("app_action", ["action": "search", "query": "SpinBoard"])
        let screenshot = computerReply("observe_launch", actions: [["type": "screenshot"]])
        let launch = toolCall("app_action", ["action": "launch", "query": target.bundleID])
        try await withModel(replies: [search, search, screenshot, launch, answer("SpinBoard открыт.")],
                            capture: { _ in frame }, applicationAgent: agent,
                            desktopAction: { _, _ in XCTFail("Observation must not click"); return "" }) { model in
            model.computerEnabled = true
            model.send("Открой SpinBoard", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 5)
            guard requests.count == 5 else { return }
            XCTAssertNil(requests[2]["tool_choice"])
            XCTAssertEqual(imageURLs(requests[2]), [frame.dataURL])
            XCTAssertTrue((requests[2]["tools"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "computer" })
            XCTAssertTrue((requests[3]["input"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "computer_call_output" })
            XCTAssertEqual(model.messages.last?.text, "SpinBoard открыт.")
        }
    }

    @MainActor
    func testNativeApplicationAmbiguityAllowsOneQuestionWithoutLaunchingOrForcingForever() async throws {
        let first = ApplicationCandidate(name: "Motor Coast", bundleID: "app.zanderrroff.motorcoast.mac",
            url: URL(fileURLWithPath: "/Applications/Motor Coast.app"))
        let second = ApplicationCandidate(name: "Motor Coast", bundleID: first.bundleID,
            url: URL(fileURLWithPath: "/Users/fixture/Applications/Motor Coast.app"))
        var queries: [String] = []
        var launches = 0
        let applications = ApplicationAgent(catalog: { query in queries.append(query); return [first, second] }, launcher: { candidate in
            launches += 1
            XCTFail("An ambiguous native catalog must never choose a launch target")
            return ApplicationLaunchReceipt(name: candidate.name, bundleID: candidate.bundleID,
                url: candidate.url, processID: 9001)
        })
        let question = "Найдены две установки Motor Coast. Какую открыть?"
        try await withModel(replies: [toolCall("app_action", ["action": "launch", "query": "Motor Coast"]), answer(question)],
            capture: { _ in XCTFail("App selection requires no desktop pixels"); throw DesktopError.screenPermission },
            applicationAgent: applications) { model in
            model.computerEnabled = true; model.screenEnabled = false
            model.send("Запусти Motor Coast", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, question)
            XCTAssertEqual(queries, ["Motor Coast"])
            XCTAssertEqual(launches, 0)
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 2, "A proven ambiguity must allow the question without repeated paid tool rounds")
            guard requests.count == 2 else { return }
            let choice = try XCTUnwrap(requests[0]["tool_choice"] as? [String: Any])
            XCTAssertEqual(choice["name"] as? String, "app_action")
            XCTAssertNil(requests[1]["tool_choice"])
            let report = String(decoding: try JSONSerialization.data(withJSONObject: requests[1], options: [.withoutEscapingSlashes]), as: UTF8.self)
            XCTAssertTrue(report.contains("ambiguous"))
            XCTAssertTrue(report.contains(first.url.path))
            XCTAssertTrue(report.contains(second.url.path))
            XCTAssertFalse(report.contains("9001"))
            XCTAssertTrue(imageURLs(requests[1]).isEmpty)
        }
    }

    @MainActor
    func testDrawingCannotFinishWithProseBeforeCreatingItsArtifact() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Canvas artifact " + UUID().uuidString
        try await withModel(replies: [answer("Premature drawing done"),
            toolCall("canvas_action", ["action": "create", "title": title, "shapes": [
                ["type": "rect", "x": 40, "y": 50, "width": 200, "height": 160, "fill": "#2040D0"]]]),
            answer("Verified the created artwork")],
            capture: { _ in XCTFail("Original artwork needs no desktop capture"); throw DesktopError.captureFailed }, workspace: workspace) { model in
            model.computerEnabled = true; model.screenEnabled = false
            model.send("Draw a picture of a blue rectangle.", showConversation: false)
            await finish(model)
            defer {
                if let window = NSApp.windows.first(where: { $0.title == "Doppiko — " + title }) {
                    window.delegate = nil; window.orderOut(nil); window.close()
                }
            }
            XCTAssertNil(model.lastError)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 3)
            XCTAssertTrue(workspace.hasDocument)
            XCTAssertEqual(workspace.shapeCount, 1)
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == "Premature drawing done" })
            XCTAssertEqual(model.messages.last?.text, "Verified the created artwork")
            XCTAssertFalse(imageURLs(try XCTUnwrap(ScreenFixtureProtocol.requests.last)).isEmpty)
        }
    }

    @MainActor
    func testArtworkRequiresCanvasCreationThenVerifiesItsRenderWithoutScreenAccess() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Forced canvas " + UUID().uuidString
        defer {
            if let window = NSApp.windows.first(where: { $0.title == "Doppiko — " + title }) {
                window.delegate = nil; window.orderOut(nil); window.close()
            }
        }
        var captures = 0
        try await withModel(replies: [toolCall("canvas_action", ["action": "create", "title": title, "shapes": [
            ["type": "rect", "x": 40, "y": 50, "width": 200, "height": 160, "fill": "#2040D0"]]]),
            answer("Verified blue rectangle")], capture: { _ in
                captures += 1; throw DesktopError.screenPermission
            }, workspace: workspace) { model in
            model.computerEnabled = true; model.screenEnabled = false
            model.decisionsEnabled = true
            model.send("Нарисуй слоника курсором", showConversation: false, inputOrigin: .voice)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Verified blue rectangle")
            XCTAssertEqual(captures, 0)
            XCTAssertTrue(workspace.hasDocument)
            XCTAssertEqual(workspace.shapeCount, 1)
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 2)
            guard requests.count == 2 else { return }
            XCTAssertEqual(toolNames(requests[0]), ["canvas_action"])
            let choice = try XCTUnwrap(requests[0]["tool_choice"] as? [String: Any])
            XCTAssertEqual(choice["type"] as? String, "function")
            XCTAssertEqual(choice["name"] as? String, "canvas_action")
            XCTAssertTrue(imageURLs(requests[0]).isEmpty)
            XCTAssertNil(requests[1]["tool_choice"], "A nonempty artifact releases the forced tool choice")
            let png = try workspace.snapshotPNGData()
            let image = try XCTUnwrap(NSBitmapImageRep(data: png))
            XCTAssertEqual(image.pixelsWide, 1000)
            XCTAssertEqual(image.pixelsHigh, 700)
            XCTAssertEqual(imageURLs(requests[1]), ["data:image/png;base64," + png.base64EncodedString()])
        }
    }

    @MainActor
    func testRejectedEmptyCanvasCreationStaysForcedUntilCorrectedArtifactExists() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Corrected canvas " + UUID().uuidString
        defer {
            if let window = NSApp.windows.first(where: { $0.title == "Doppiko — " + title }) {
                window.delegate = nil; window.orderOut(nil); window.close()
            }
        }
        try await withModel(replies: [toolCall("canvas_action", ["action": "create", "title": title, "shapes": []]),
            toolCall("canvas_action", ["action": "create", "title": title, "shapes": [
                ["type": "ellipse", "x": 50, "y": 60, "width": 200, "height": 180, "fill": "#E02030"]]]),
            answer("Verified corrected red ellipse")], capture: { _ in
                XCTFail("Canvas recovery must not request desktop pixels"); throw DesktopError.screenPermission
            }, workspace: workspace) { model in
            model.computerEnabled = true; model.screenEnabled = false
            let firstHeld = expectation(description: "First canvas request reached the transport")
            ScreenFixtureProtocol.holdNextResponse { firstHeld.fulfill() }
            model.send("Draw a picture of a red ellipse.", showConversation: false)
            await fulfillment(of: [firstHeld], timeout: 2)
            let correctedHeld = expectation(description: "Invalid create rejected before the corrected response")
            ScreenFixtureProtocol.holdNextResponse { correctedHeld.fulfill() }
            ScreenFixtureProtocol.releaseHeldResponse()
            await fulfillment(of: [correctedHeld], timeout: 2)
            XCTAssertTrue(model.isBusy)
            XCTAssertNil(model.lastError)
            XCTAssertFalse(workspace.hasDocument, "Rejecting an empty create must not manufacture fallback artwork")
            XCTAssertEqual(workspace.shapeCount, 0)
            XCTAssertEqual(workspace.revision, 0)
            XCTAssertThrowsError(try workspace.snapshotPNGData())
            XCTAssertFalse(NSApp.windows.contains { $0.title == "Doppiko — " + title })
            let pending = ScreenFixtureProtocol.requests
            XCTAssertEqual(pending.count, 2)
            for request in pending {
                XCTAssertTrue(toolNames(request).contains("canvas_action"))
                let choice = try XCTUnwrap(request["tool_choice"] as? [String: Any])
                XCTAssertEqual(choice["type"] as? String, "function")
                XCTAssertEqual(choice["name"] as? String, "canvas_action")
                XCTAssertTrue(imageURLs(request).isEmpty)
            }
            let correctionRequest = try XCTUnwrap(pending.last)
            let correctionText = String(decoding: try JSONSerialization.data(withJSONObject: correctionRequest), as: UTF8.self)
            XCTAssertTrue(correctionText.contains("shapes must contain 1–48 items."), "The retry must include the actual validation failure")
            ScreenFixtureProtocol.releaseHeldResponse()
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Verified corrected red ellipse")
            XCTAssertTrue(workspace.hasDocument)
            XCTAssertEqual(workspace.shapeCount, 1)
            XCTAssertEqual(workspace.revision, 1)
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 3)
            let final = try XCTUnwrap(requests.last)
            XCTAssertNil(final["tool_choice"])
            let pngURL = "data:image/png;base64," + (try workspace.snapshotPNGData()).base64EncodedString()
            XCTAssertEqual(imageURLs(final), [pngURL])
        }
    }

    @MainActor
    func testExactDesktopDrawingRequestDoesNotRequireOrReplaceExistingCanvas() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Existing canvas " + UUID().uuidString
        _ = try await workspace.perform(["action": "create", "title": title, "shapes": [
            ["type": "rect", "x": 40, "y": 50, "width": 200, "height": 160, "fill": "#2040D0"]
        ]])
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Doppiko — " + title })
        defer { window.delegate = nil; window.orderOut(nil); window.close() }
        let before = try workspace.snapshotPNGData()
        let desktop = try makeSnapshot()
        let fresh = try makeSnapshot(red: 0.8)
        let points: [[String: Double]] = [["x": 24, "y": 32], ["x": 24, "y": 16], ["x": 30, "y": 12],
                                         ["x": 34, "y": 16], ["x": 34, "y": 32], ["x": 24, "y": 32]]
        var captures = 0
        var draws = 0
        try await withModel(replies: [toolCall("desktop_action", ["action": "draw", "shape": "path", "points": points]),
            answer("Desktop drawing verified")], capture: { _ in
            captures += 1; return captures == 1 ? desktop : fresh
        }, workspace: workspace, desktopAction: { arguments, snapshot in
            draws += 1
            XCTAssertEqual(arguments["action"] as? String, "draw")
            XCTAssertEqual(arguments["shape"] as? String, "path")
            XCTAssertEqual(snapshot.dataURL, desktop.dataURL, "The tool must use the actual pre-action fixture frame")
            let received = try XCTUnwrap(arguments["points"] as? [[String: Any]])
            XCTAssertEqual(received.count, points.count)
            for (actual, expected) in zip(received, points) {
                let x = try XCTUnwrap(actual["x"] as? Double)
                let y = try XCTUnwrap(actual["y"] as? Double)
                XCTAssertEqual(x, try XCTUnwrap(expected["x"]))
                XCTAssertEqual(y, try XCTUnwrap(expected["y"]))
                XCTAssertTrue((0..<Double(snapshot.width)).contains(x))
                XCTAssertTrue((0..<Double(snapshot.height)).contains(y))
            }
            // Exercise AppModel's native-result path without moving a cursor,
            // sending input or installing a real desktop annotation.
            return "{\"status\":\"completed\",\"kind\":\"owned_fixture_draw\",\"pointCount\":6}"
        }) { model in
            model.computerEnabled = true; model.screenEnabled = true
            model.send("Худопика, короче, я хочу, чтобы ты нарисовал на рабочем столе императора.", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError, "A screen overlay request must not fail the artwork-document guard")
            XCTAssertEqual(model.messages.last?.text, "Desktop drawing verified")
            XCTAssertEqual(draws, 1)
            XCTAssertEqual(captures, 2, "The drawing must be followed by a fresh fixture observation")
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 2)
            guard requests.count == 2 else { return }
            for request in requests {
                XCTAssertTrue(toolNames(request).contains("desktop_action"))
                XCTAssertFalse(toolNames(request).contains("canvas_action"), "An old document must not redirect an explicit desktop request")
                XCTAssertNil(request["tool_choice"])
            }
            XCTAssertEqual(imageURLs(requests[0]), [desktop.dataURL])
            XCTAssertEqual(imageURLs(requests[1]), [fresh.dataURL])
            let verification = String(decoding: try JSONSerialization.data(withJSONObject: requests[1]), as: UTF8.self)
            XCTAssertTrue(verification.contains("owned_fixture_draw"))
            XCTAssertEqual(workspace.revision, 1)
            XCTAssertEqual(workspace.shapeCount, 1)
            XCTAssertEqual(window.title, "Doppiko — " + title)
            XCTAssertEqual(try workspace.snapshotPNGData(), before)
        }
    }

    @MainActor
    func testInspectingOldArtworkDoesNotSatisfyNewDrawingCreation() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Old artwork " + UUID().uuidString
        _ = try await workspace.perform(["action": "create", "title": title, "shapes": [
            ["type": "rect", "x": 40, "y": 50, "width": 200, "height": 160, "fill": "#2040D0"]
        ]])
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Doppiko — " + title })
        defer { window.delegate = nil; window.orderOut(nil); window.close() }
        let oldPNG = try workspace.snapshotPNGData()
        try await withModel(replies: [toolCall("canvas_action", ["action": "inspect"]),
            answer("Prematurely claimed the old artwork was new"),
            toolCall("canvas_action", ["action": "create", "title": title, "shapes": [
                ["type": "ellipse", "x": 50, "y": 60, "width": 200, "height": 180, "fill": "#E02030"]]]),
            answer("Verified the new red ellipse")], capture: { _ in
                XCTFail("New canvas artwork needs no desktop capture"); throw DesktopError.screenPermission
            }, workspace: workspace) { model in
            model.computerEnabled = true; model.screenEnabled = false
            model.send("Draw a new picture of a red ellipse.", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Verified the new red ellipse")
            XCTAssertFalse(model.messages.contains { $0.text == "Prematurely claimed the old artwork was new" })
            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 4)
            guard requests.count == 4 else { return }
            for request in requests.prefix(3) {
                let choice = try XCTUnwrap(request["tool_choice"] as? [String: Any])
                XCTAssertEqual(choice["type"] as? String, "function")
                XCTAssertEqual(choice["name"] as? String, "canvas_action")
            }
            let oldURL = "data:image/png;base64," + oldPNG.base64EncodedString()
            XCTAssertEqual(imageURLs(requests[1]), [oldURL])
            XCTAssertEqual(imageURLs(requests[2]), [oldURL])
            XCTAssertNil(requests[3]["tool_choice"])
            XCTAssertEqual(workspace.shapeCount, 1)
            XCTAssertEqual(workspace.revision, 2)
            let newPNG = try workspace.snapshotPNGData()
            XCTAssertNotEqual(newPNG, oldPNG)
            XCTAssertEqual(imageURLs(requests[3]), ["data:image/png;base64," + newPNG.base64EncodedString()])
        }
    }

    @MainActor
    func testDrawingRenderSurvivesBookkeepingAndDesktopCaptureEvenWhenWindowIsHidden() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Canvas pipeline " + UUID().uuidString
        let create = toolCall("canvas_action", ["action": "create", "title": title, "shapes": [
            ["type": "ellipse", "x": 50, "y": 60, "width": 200, "height": 180, "fill": "#E02030"]]])
        let desktop = try makeSnapshot()
        try await withModel(replies: [create, toolCall("task_state", ["action": "status"]),
                                     readScreenCall(), answer("The red circle is verified in the document render.")],
                            capture: { _ in desktop }, workspace: workspace) { model in
            model.computerEnabled = true
            model.prepareForScreenCapture = {
                NSApp.windows.first(where: { $0.title == "Doppiko — " + title })?.orderOut(nil)
            }
            model.send("Draw a picture of a red circle.", showConversation: false)
            await finish(model)
            defer {
                if let window = NSApp.windows.first(where: { $0.title == "Doppiko — " + title }) {
                    window.delegate = nil; window.orderOut(nil); window.close()
                }
            }
            XCTAssertNil(model.lastError)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 4)
            XCTAssertFalse(workspace.isVisible)
            let pngURL = "data:image/png;base64," + (try workspace.snapshotPNGData()).base64EncodedString()
            for request in ScreenFixtureProtocol.requests.dropFirst() {
                XCTAssertTrue(imageURLs(request).contains(pngURL), "A bookkeeping or desktop round must not drop artwork")
            }
            let final = try XCTUnwrap(ScreenFixtureProtocol.requests.last)
            XCTAssertTrue(imageURLs(final).contains(desktop.dataURL))
            XCTAssertEqual(imageURLs(final).filter { $0 == pngURL }.count, 1)
        }
    }

    @MainActor
    func testCanvasRenderSurvivesPlanCompletionReminderWithoutScreenPermission() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Canvas reminder " + UUID().uuidString
        try await withModel(replies: [toolCall("task_state", ["action": "plan", "steps": ["Draw and verify"]]),
            toolCall("canvas_action", ["action": "create", "title": title, "shapes": [
                ["type": "rect", "x": 50, "y": 60, "width": 200, "height": 180, "fill": "#2040D0"]]]),
            answer("Premature completion"),
            toolCall("task_state", ["action": "update", "step": 1, "status": "completed", "observation": "The attached render shows the blue rectangle."]),
            answer("Verified blue rectangle")], capture: { _ in XCTFail("Canvas verification needs no screen permission"); throw DesktopError.screenPermission }, workspace: workspace) { model in
            model.computerEnabled = true; model.screenEnabled = false
            model.send("Draw a picture of a blue rectangle.", showConversation: false)
            await finish(model)
            defer {
                if let window = NSApp.windows.first(where: { $0.title == "Doppiko — " + title }) {
                    window.delegate = nil; window.orderOut(nil); window.close()
                }
            }
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Verified blue rectangle")
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == "Premature completion" })
            let pngURL = "data:image/png;base64," + (try workspace.snapshotPNGData()).base64EncodedString()
            for request in ScreenFixtureProtocol.requests.dropFirst(2) { XCTAssertTrue(imageURLs(request).contains(pngURL)) }
        }
    }

    @MainActor
    func testSendingSelectedBuildingsPreparesOriginalsAndVerifiesActualOutgoingImages() async throws {
        let chat = try LocalImageChat()
        defer { chat.cleanUp() }
        let source = try chat.source()
        chat.recipient = "Other Chat"
        let request = "Отправь два снимка зданий Test Contact в Telegram."
        let drawing = toolCall("desktop_action",["action":"draw","shape":"circle","x":20,"y":25])
        let prepare = toolCall("prepare_images",["items":LocalImageChat.sourceBoxes,"recipient":"Test Contact","messenger":"Telegram"])
        let attach = toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])
        let send = toolCall("submit_images",["box":LocalImageChat.send,"boxes":LocalImageChat.preview])
        let verify = toolCall("verify_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer,"boxes":LocalImageChat.outgoing])
        let lookup = toolCall("cannot_verify",["reason":"Unable to verify the recipient."])
        let choose = toolCall("choose_contact",["box":LocalImageChat.result])
        try await withModel(replies:[drawing,prepare,lookup,choose,attach,send,verify],capture:{ _ in source },
            desktopAction:{ _,_ in XCTFail("A selection share dispatched a generic desktop action"); return "" },
            sharingMessenger:{ app in XCTAssertEqual(app,"Telegram"); return chat.host }) { model in
                model.computerEnabled = true
                model.send(request,showConversation:false,inputOrigin:.voice)
                await waitForShare(model) { !model.isBusy }
                XCTAssertNil(model.lastError)
                XCTAssertEqual(chat.navigation,["search Test Contact","open Test Contact"])
                XCTAssertEqual(chat.sendClicks,1)
                XCTAssertEqual(chat.pasteCount,1)
                XCTAssertEqual(chat.outgoing.count,2)
                XCTAssertTrue(model.messages.last?.text.contains("Test Contact") == true)
                for request in ScreenFixtureProtocol.requests {
                    XCTAssertFalse(toolNames(request).contains("canvas_action"))
                    XCTAssertFalse(toolNames(request).contains("desktop_action"))
                    XCTAssertFalse(toolNames(request).contains("computer"))
                }
            }
    }

    @MainActor
    func testFourScreenObjectsSurviveANewFrameAndBareSendThroughVerifiedDelivery() async throws {
        let chat = try LocalImageChat(count:4)
        defer { chat.cleanUp() }
        chat.reverseGallery = true
        let source = try chat.source()
        var frame = source
        let selected = toolCall("select_screen_objects",["objects":chat.sourceRegions])
        let who = toolCall("share_destination",["recipient":"Test Contact","messenger":"Telegram"])
        let paste = toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])
        let submit = toolCall("submit_images",["box":LocalImageChat.send,"boxes":chat.previewRegions])
        let verified = toolCall("verify_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer,"boxes":chat.outgoingRegions])
        try await withModel(replies:[selected,who,paste,submit,verified],capture:{ _ in frame },
                            sharingMessenger:{ _ in chat.host }) { model in
            model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
            model.send("Выдели четыре здания на фото")
            await waitForShare(model) { !model.isBusy }
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.selectedObjectIDs,[1,2,3,4])
            let originals = try ScreenObjectSelection.observations(from:chat.sourceRegions,on:source,minimum:4).map { try XCTUnwrap($0.jpeg) }
            frame = try chat.frame()
            model.send("Ну давай, отправь")
            await waitForShare(model) { !model.isBusy }
            XCTAssertTrue(model.messages.last?.text.contains("4") == true)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count,1,"The local selection is already complete")
            model.send("Test Contact в Telegram")
            await waitForShare(model) { model.pendingApproval != nil }
            XCTAssertEqual(model.shareApprovalImages.map(\.bytes),originals)
            XCTAssertEqual(chat.pasteCount,0)
            model.approvePendingAction()
            await waitForShare(model) { !model.isBusy }
            XCTAssertNil(model.lastError)
            XCTAssertEqual(chat.outgoing,originals)
            XCTAssertEqual(chat.sendClicks,1)
            model.newConversation()
            XCTAssertTrue(model.selectedObjectIDs.isEmpty)
        }
    }

    @MainActor
    func testEditingTheBasketUsesItsOrderAndNeverReselectsTheChangedDesktop() async throws {
        let chat = try LocalImageChat(count:4)
        defer { chat.cleanUp() }
        let source = try chat.source()
        let objects = try ScreenObjectSelection.observations(from:chat.sourceRegions,on:source,minimum:4)
        let expected = try [objects[2],objects[3]].map { try XCTUnwrap($0.jpeg) }
        var frame = source
        let select = toolCall("select_screen_objects",["objects":chat.sourceRegions])
        let guessed = toolCall("prepare_images",["items":[["object":1]],"messenger":"Telegram","recipient":"Test Contact"])
        let paste = toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])
        try await withModel(replies:[select,guessed,paste],capture:{ _ in frame },sharingMessenger:{ _ in chat.host }) { model in
            model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
            model.send("Select four objects on the screen")
            await waitForShare(model) { !model.isBusy }
            model.toggleSelectedObject(2)
            XCTAssertEqual(model.selectedObjectIDs,[1,3,4])
            frame = try chat.frame()
            model.send("Send the second and the last to Test Contact in Telegram")
            await waitForShare(model) { model.pendingApproval != nil }
            XCTAssertEqual(model.shareApprovalImages.map(\.bytes),expected)
            XCTAssertTrue(imageURLs(ScreenFixtureProtocol.requests[1]).isEmpty)
            model.rejectPendingAction()
            await waitForShare(model) { !model.isBusy }
            XCTAssertTrue(chat.outgoing.isEmpty)
        }
    }

    @MainActor
    func testWallpaperAttachmentsKeepCaptionThroughDestinationFollowup() async throws {
        let chat = try LocalImageChat(count:3)
        defer { chat.cleanUp() }
        let source = try chat.source()
        let replies = [
            toolCall("prepare_images",["items":chat.sourceRegions,"recipient":"Test Contact"]),
            toolCall("share_destination",["messenger":"Telegram"]),
            toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer]),
            toolCall("fill_caption",["box":LocalImageChat.captionBox,"boxes":chat.previewRegions]),
            toolCall("submit_images",["box":LocalImageChat.send,"boxes":chat.previewRegions,"caption_box":LocalImageChat.captionBox]),
            toolCall("verify_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer,"boxes":chat.outgoingRegions,"caption_box":LocalImageChat.captionBox])]
        try await withModel(replies:replies,capture:{ _ in source },sharingMessenger:{ _ in chat.host }) { model in
            model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
            model.send("Отправь эти три изображения Test Contact с подписью «Hello skyline»")
            await waitForShare(model) { !model.isBusy }
            model.send("Telegram")
            await waitForShare(model) { model.pendingApproval != nil }
            XCTAssertTrue(model.pendingApproval?.contains("Hello skyline") == true)
            model.approvePendingAction()
            await waitForShare(model) { !model.isBusy }
            XCTAssertNil(model.lastError)
            XCTAssertEqual(chat.outgoing.count,3)
            XCTAssertEqual(chat.sendClicks,1)
            XCTAssertEqual(chat.sentCaption,"Hello skyline")
        }
    }

    @MainActor
    func testRepeatedPointingContinuesPendingShareWithoutRepeatingTheSendVerb() async throws {
        let chat = try LocalImageChat(count:3)
        defer { chat.cleanUp() }
        let source = try chat.source()
        let draft = toolCall("prepare_images",["items":chat.sourceRegions,"recipient":"Test Contact"])
        let refresh = toolCall("share_destination",["recipient":"Test Contact"])
        let messenger = toolCall("share_destination",["messenger":"Telegram"])
        let paste = toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])
        try await withModel(replies:[draft,refresh,messenger,paste],capture:{ _ in source },sharingMessenger:{ _ in chat.host }) { model in
            model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
            model.send("Отправь эти три изображения Test Contact")
            await waitForShare(model) { !model.isBusy }
            model.send("Ну вот, я показываю. Вот этот, вот этот и вот этот.")
            await waitForShare(model) { !model.isBusy }
            XCTAssertTrue(model.messages.last?.text.contains("Test Contact") == true)
            model.send("Telegram")
            await waitForShare(model) { model.pendingApproval != nil }
            XCTAssertEqual(model.shareApprovalImages.count,3)
            XCTAssertEqual(chat.sendClicks,0)
            model.rejectPendingAction()
            await waitForShare(model) { !model.isBusy }
        }
    }

    @MainActor
    func testAdditionalPointerSelectionsArrivingDuringPlanningAreKeptAsOriginalAttachments() async throws {
        let chat = try LocalImageChat()
        defer { chat.cleanUp() }
        var source = try chat.source()
        let replies = [toolCall("unavailable_selection",[:]),
                       toolCall("prepare_images",["all_current":true,"messenger":"Telegram"]),
                       toolCall("share_destination",["recipient":"Test Contact"]),
                       toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])]
        try await withModel(replies:replies,capture:{ _ in source },sharingMessenger:{ _ in chat.host }) { model in
            model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
            let started = expectation(description:"Selection request started")
            ScreenFixtureProtocol.holdNextResponse { started.fulfill() }
            model.send("Отправь все снимки выделенных зданий в Telegram",showConversation:false,inputOrigin:.voice)
            await fulfillment(of:[started],timeout:4)
            for bytes in chat.originals {
                model.rememberPointedObject(.init(kind:.loop,time:Date(),displayID:1,area:.zero,label:"",jpeg:bytes))
            }
            source = try chat.frame()
            ScreenFixtureProtocol.releaseHeldResponse()
            await waitForShare(model) { !model.isBusy }
            XCTAssertTrue(model.messages.last?.text.contains("2") == true)
            model.send("Test Contact")
            await waitForShare(model) { model.pendingApproval != nil }
            XCTAssertEqual(model.shareApprovalImages.map(\.bytes),chat.originals)
            model.rejectPendingAction()
            await waitForShare(model) { !model.isBusy }
            XCTAssertEqual(chat.pasteCount,0)
        }
    }

    @MainActor
    func testUnspecifiedPersonRetainsOriginalBatchForDestinationReplyAndRefusalNeverPastes() async throws {
        let chat = try LocalImageChat()
        defer { chat.cleanUp() }
        var screen = try chat.source()
        let replies = [toolCall("prepare_images",["items":LocalImageChat.sourceBoxes,"recipient":"человеку","messenger":"Telegram"]),
                       toolCall("share_destination",["recipient":"Test Contact"]),
                       toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])]
        try await withModel(replies:replies,capture:{ _ in screen },sharingMessenger:{ _ in chat.host }) { model in
            model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
            model.send("Отправь снимки выделенных зданий человеку в Telegram.")
            await waitForShare(model) { !model.isBusy }
            XCTAssertTrue(model.messages.last?.text.contains("2") == true)
            XCTAssertEqual(chat.pasteCount,0)
            screen = try chat.frame()
            model.send("Test Contact")
            await waitForShare(model) { model.pendingApproval != nil }
            XCTAssertEqual(model.shareApprovalImages.count,2)
            model.rejectPendingAction()
            await waitForShare(model) { !model.isBusy }
            XCTAssertEqual(chat.pasteCount,0)
            XCTAssertEqual(chat.sendClicks,0)
            XCTAssertFalse(ScreenFixtureProtocol.requests.dropFirst().contains { toolNames($0).contains("prepare_images") })
        }
    }

    @MainActor
    func testTwoMatchingContactsAskForAnExactHandleBeforeAnyPaste() async throws {
        let chat = try LocalImageChat()
        defer { chat.cleanUp() }
        chat.recipient = "Other Chat"
        chat.duplicateSearchResult = true
        let source = try chat.source()
        let replies = [toolCall("prepare_images",["items":LocalImageChat.sourceBoxes,"recipient":"Test Contact","messenger":"Telegram"]),
                       toolCall("search_contact",["box":LocalImageChat.search]),
                       toolCall("choose_contact",["box":LocalImageChat.result])]
        try await withModel(replies:replies,capture:{ _ in source },sharingMessenger:{ _ in chat.host }) { model in
            model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
            model.send("Send these images to Test Contact in Telegram")
            await waitForShare(model) { !model.isBusy }
            XCTAssertTrue(model.messages.last?.text.lowercased().contains("username") == true)
            XCTAssertEqual(chat.pasteCount,0)
            XCTAssertEqual(chat.sendClicks,0)
            XCTAssertEqual(chat.recipient,"Other Chat")
        }
    }

    @MainActor
    func testReplaceFourOldAttachmentsWithFiveRequestedImages() async throws {
        for approved in [false,true] {
            let chat = try LocalImageChat(count:5)
            defer { chat.cleanUp() }
            chat.preview = Array(chat.originals.prefix(4))
            chat.requiresDiscard = true
            let source = try chat.source()
            let prepare = toolCall("prepare_images",["items":chat.sourceRegions,"recipient":"Test Contact","messenger":"Telegram"])
            let replace = toolCall("replace_media_draft",["header":LocalImageChat.header,"box":LocalImageChat.captionBox])
            let attach = toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])
            let submit = toolCall("submit_images",["box":LocalImageChat.send,"boxes":chat.previewRegions])
            let verify = toolCall("verify_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer,"boxes":chat.outgoingRegions])
            let stale = toolCall("cannot_verify",["reason":"A draft with 4 media covers the chat."])
            let discard = toolCall("confirm_discard_draft",["box":LocalImageChat.send])
            var warning: DesktopSnapshot?
            var recovery: [[String:Any]] = []
            if approved, let path = ProcessInfo.processInfo.environment["DOPPIKO_STORAGE_FIXTURE"] {
                let data = try Data(contentsOf:URL(fileURLWithPath:path))
                let image = try XCTUnwrap(NSBitmapImageRep(data:data))
                warning = DesktopSnapshot(jpegData:data,width:image.pixelsWide,height:image.pixelsHigh,displayBounds:CGRect(x:0,y:0,width:image.pixelsWide,height:image.pixelsHigh),displayID:1,cursor:.zero,trail:[],capturedAt:Date())
                recovery.append(toolCall("acknowledge_storage_notice",["box":["x":986,"y":824,"width":76,"height":48],"body":["x":765,"y":602,"width":515,"height":195]]))
            }
            let underlying = chat.host
            let host = SelectedImageDelivery.Messenger(pid:underlying.pid,capture:{
                if let warning { return warning }
                return try underlying.capture()
            },perform:{ command,frame in
                if warning != nil {
                    XCTAssertEqual(command["action"] as? String,"click")
                    XCTAssertEqual(command["x"] as? CGFloat,1024)
                    XCTAssertEqual(command["y"] as? CGFloat,848)
                    warning = nil
                } else { try await underlying.perform(command,frame) }
            },afterApproval:underlying.afterApproval,pasteboard:underlying.pasteboard)
            try await withModel(replies:[prepare] + recovery + [stale,replace,discard,attach,submit,verify],capture:{ _ in source },sharingMessenger:{ _ in host }) { model in
                model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
                model.send("Send these five images to Test Contact in Telegram")
                await waitForShare(model) { model.pendingApproval != nil }
                XCTAssertEqual(model.shareApprovalImages.count,5)
                if approved { model.approvePendingAction() } else { model.rejectPendingAction() }
                await waitForShare(model) { !model.isBusy }
                XCTAssertNil(model.lastError)
                XCTAssertEqual(chat.pasteCount,approved ? 1 : 0)
                XCTAssertEqual(chat.sendClicks,approved ? 1 : 0)
                XCTAssertEqual(chat.outgoing.count,approved ? 5 : 0)
                XCTAssertEqual(chat.preview.count,approved ? 0 : 4)
            }
        }
    }

    @MainActor
    func testPreviewRecipientRecoveryAndChangedChatAfterPaste() async throws {
        for changed in [false,true] {
            let chat = try LocalImageChat()
            defer { chat.cleanUp() }
            if changed { chat.recipientAfterPaste = "Other Contact" }
            let source = try chat.source()
            let prepare = toolCall("prepare_images",["items":LocalImageChat.sourceBoxes,"recipient":"Test Contact","messenger":"Telegram"])
            let attach = toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])
            let blocked = toolCall("cannot_verify",["reason":"Cannot see the recipient in the media preview."])
            let padded = LocalImageChat.preview.map { tile in
                ["x":tile["x"]! - 6, "y":tile["y"]! - 6, "width":tile["width"]! + 12, "height":tile["height"]! + 12]
            }
            let submit = toolCall("submit_images",["box":LocalImageChat.send,"boxes":padded])
            let verify = toolCall("verify_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer,"boxes":LocalImageChat.outgoing])
            try await withModel(replies:[prepare,attach,blocked,submit,changed ? blocked : verify],capture:{ _ in source },sharingMessenger:{ _ in chat.host }) { model in
                model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
                model.send("Send these images to Test Contact in Telegram")
                await waitForShare(model) { model.pendingApproval != nil }
                model.approvePendingAction()
                await waitForShare(model) { !model.isBusy }
                XCTAssertEqual(chat.pasteCount,1)
                XCTAssertEqual(chat.sendClicks,changed ? 0 : 1)
                XCTAssertEqual(chat.outgoing.count,changed ? 0 : 2)
                XCTAssertEqual(model.lastError == nil,!changed)
            }
        }
    }

    @MainActor
    func testChangedRecipientAfterPermissionAndUnchangedPreviewCannotReportDelivery() async throws {
        for switchChat in [true,false] {
            let chat = try LocalImageChat()
            defer { chat.cleanUp() }
            chat.forwardsClicks = false
            let prepare = toolCall("prepare_images",["items":LocalImageChat.sourceBoxes,"recipient":"Test Contact","messenger":"Telegram"])
            let attach = toolCall("attach_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer])
            let send = toolCall("submit_images",["box":LocalImageChat.send,"boxes":LocalImageChat.preview])
            let bogus = toolCall("verify_images",["box":LocalImageChat.header,"composer":LocalImageChat.composer,"boxes":LocalImageChat.preview])
            let stop = toolCall("cannot_verify",["reason":"The attachment preview is still open."])
            let source = try chat.source()
            try await withModel(replies:[prepare,attach,send,bogus,stop],capture:{ _ in source },sharingMessenger:{ _ in chat.host }) { model in
                model.confirmOrdinaryImageSend = true
            model.computerEnabled = true
                model.send("Send these two images to Test Contact in Telegram")
                await waitForShare(model) { model.pendingApproval != nil }
                if switchChat { chat.recipient = "Wrong Person" }
                model.approvePendingAction()
                await waitForShare(model) { !model.isBusy }
                XCTAssertNotNil(model.lastError)
                XCTAssertEqual(chat.pasteCount,switchChat ? 0 : 1)
                XCTAssertEqual(chat.sendClicks,switchChat ? 0 : 1)
                XCTAssertTrue(chat.outgoing.isEmpty)
            }
        }
    }

    @MainActor private func waitForShare(_ model: AppModel, until ready: () -> Bool) async {
        let deadline = Date().addingTimeInterval(45)
        while !ready(), model.isBusy, Date() < deadline { try? await Task.sleep(for:.milliseconds(20)) }
        XCTAssertTrue(ready(),model.lastError ?? "Sharing fixture did not reach the expected state.")
    }

    private func toolCall(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        let encoded = (try? JSONSerialization.data(withJSONObject: arguments)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return ["id": UUID().uuidString, "status": "completed", "usage": ["input_tokens": 100, "output_tokens": 20],
                "output": [["type": "function_call", "status": "completed", "name": name, "call_id": UUID().uuidString, "arguments": encoded]]]
    }

    @MainActor
    func testOriginalComparisonEvidenceSurvivesFreshReadScreenWithoutReplacingCurrentActionImage() async throws {
        var original = try makeSnapshot()
        original.gestureRegions = [
            .init(bounds: CGRect(x: 4, y: 5, width: 14, height: 12), samples: [], startedAt: 1.25, endedAt: 2.75),
            .init(bounds: CGRect(x: 38, y: 20, width: 18, height: 14), samples: [], startedAt: 4.25, endedAt: 5.75)
        ]
        original.focusImages = [
            .init(data: original.jpegData, region: CGRect(x: 2, y: 3, width: 20, height: 18), objectIndices: [1]),
            .init(data: original.jpegData, region: CGRect(x: 34, y: 18, width: 26, height: 20), objectIndices: [2])
        ]
        let fresh = try makeSnapshot(red: 0.8)
        XCTAssertTrue(fresh.gestureRegions.isEmpty)
        XCTAssertTrue(fresh.allFocusImages.isEmpty)
        XCTAssertNotEqual(original.dataURL, fresh.dataURL)
        var captures = 0
        try await withModel(replies: [readScreenCall(), answer("Both original objects remain available")], capture: { _ in
            captures += 1
            return captures == 1 ? original : fresh
        }) { model in
            model.send("Compare both objects I circled.", showConversation: false, inputOrigin: .voice)
            await finish(model)
            XCTAssertEqual(captures, 2)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 2)
            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.last)
            XCTAssertEqual(imageURLs(request), [fresh.dataURL] + original.allFocusImages.map(\.dataURL),
                           "Current action coordinates belong to the fresh first image; original ROIs remain reference evidence")
            let inputs = request["input"] as? [[String: Any]] ?? []
            let text = inputs.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
            XCTAssertTrue(text.contains("historical reference images"))
            XCTAssertTrue(text.contains("only the current full screenshot is authoritative for actions"))
            XCTAssertTrue(text.contains("Object 1: CLOSED LOOP"))
            XCTAssertTrue(text.contains("Object 2: CLOSED LOOP"))
            XCTAssertTrue(text.contains("1.25–2.75s"))
            XCTAssertTrue(text.contains("4.25–5.75s"))
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testFinalAnswerCitationURLsRemainInProviderHistoryOnTheNextTurn() async throws {
        var cited = answer("A place reference.")
        cited["output"] = [["type": "message", "status": "completed", "content": [["type": "output_text",
            "text": "A place reference.", "annotations": [["type": "url_citation", "start_index": 0, "end_index": 17,
                "url": "https://example.com/source", "title": "Place source"]]]]]]
        try await withModel(replies: [cited, answer("The saved source supports it")], capture: { _ in throw DesktopError.captureFailed }) { model in
            model.send("Tell me a fact.", showConversation: false)
            await finish(model)
            XCTAssertEqual(model.messages.last?.citations.first?.url, "https://example.com/source")
            model.send("Which source supported that answer?", showConversation: false)
            await finish(model)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 2)
            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.last)
            let inputs = request["input"] as? [[String: Any]] ?? []
            let assistantHistory = inputs.filter { $0["role"] as? String == "assistant" }
                .compactMap { $0["content"] as? String }.joined(separator: "\n")
            XCTAssertTrue(assistantHistory.contains("https://example.com/source"))
            XCTAssertTrue(assistantHistory.contains("Historical cited sources"))
            XCTAssertTrue(assistantHistory.contains("Place source"))
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testSpokenComparisonSendsBothIndicatedObjectsAndEveryMappedFocusImage() async throws {
        var snapshot = try makeSnapshot()
        let first = CGRect(x: 4, y: 5, width: 14, height: 12)
        let second = CGRect(x: 38, y: 20, width: 18, height: 14)
        snapshot.gestureRegions = [
            .init(bounds: first, samples: [], startedAt: 1.25, endedAt: 2.75),
            .init(bounds: second, samples: [], startedAt: 4.25, endedAt: 5.75)
        ]
        snapshot.focusImages = [
            .init(data: snapshot.jpegData, region: CGRect(x: 2, y: 3, width: 20, height: 18), objectIndices: [1]),
            .init(data: snapshot.jpegData, region: CGRect(x: 34, y: 18, width: 26, height: 20), objectIndices: [2])
        ]
        try await withModel(replies: [answer("Compared both objects")], capture: { _ in snapshot }) { model in
            model.send("Compare the two objects I circled.", showConversation: false, inputOrigin: .voice)
            await finish(model)
            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.first)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
            XCTAssertEqual(imageURLs(request), [snapshot.dataURL] + snapshot.allFocusImages.map(\.dataURL))
            XCTAssertEqual(imageURLs(request).count, 3)
            let input = request["input"] as? [[String: Any]] ?? []
            let text = input.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
            XCTAssertTrue(text.contains("Object 1: CLOSED LOOP [x=4, y=5, width=14, height=12]"))
            XCTAssertTrue(text.contains("Object 2: CLOSED LOOP [x=38, y=20, width=18, height=14]"))
            XCTAssertTrue(text.contains("1.25–2.75s"))
            XCTAssertTrue(text.contains("4.25–5.75s"))
            XCTAssertTrue(text.contains("fullX=2.00+normalizedZoomX*20.00"))
            XCTAssertTrue(text.contains("fullY=3.00+normalizedZoomY*18.00"))
            XCTAssertTrue(text.contains("fullX=34.00+normalizedZoomX*26.00"))
            XCTAssertTrue(text.contains("fullY=18.00+normalizedZoomY*20.00"))
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testBackgroundVoiceKeepsWindowsHiddenAcrossEveryReadScreenRound() async throws {
        let snapshot = try makeSnapshot()
        var prepared = 0, restores: [Bool] = []
        try await withModel(replies: [readScreenCall(), readScreenCall(), answer("Finished quietly")], capture: { _ in snapshot }) { model in
            model.prepareForScreenCapture = { prepared += 1 }
            model.finishScreenCapture = { restores.append($0) }
            model.send("Compare what I am pointing at.", showConversation: false, inputOrigin: .voice)
            await finish(model)
            XCTAssertEqual(prepared, 3, "Release capture plus both tool captures must use the same UI lease policy")
            XCTAssertEqual(restores, [false, false, false])
            XCTAssertFalse(model.isConversationVisible)
            XCTAssertEqual(model.messages.last?.text, "Finished quietly")
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testExplicitlyOpeningInterfacePermitsOnlySubsequentCaptureRestoration() async throws {
        let snapshot = try makeSnapshot()
        var restores: [Bool] = []
        try await withModel(replies: [readScreenCall(), answer("Visible by request")], capture: { _ in snapshot }) { model in
            model.finishScreenCapture = { restores.append($0) }
            let responseHeld = expectation(description: "First background response held")
            ScreenFixtureProtocol.holdNextResponse { responseHeld.fulfill() }
            model.send("Explain this screen.", showConversation: false, inputOrigin: .voice)
            await fulfillment(of: [responseHeld], timeout: 2)
            XCTAssertTrue(model.backgroundVoiceOperation)
            XCTAssertEqual(restores, [false])
            model.noteUserInterfaceOpened()
            model.isConversationVisible = true // Visibility intent only; no native window is created.
            XCTAssertFalse(model.backgroundVoiceOperation)
            ScreenFixtureProtocol.releaseHeldResponse()
            await finish(model)
            XCTAssertEqual(restores, [false, true])
            XCTAssertTrue(model.isConversationVisible)
            XCTAssertEqual(model.messages.last?.text, "Visible by request")
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testWebSearchPreferenceAddsBoundedNativeToolAndSourceInclusion() async throws {
        try await withModel(replies: [answer("Source-backed answer")], capture: { _ in throw DesktopError.captureFailed }) { model in
            model.webSearchEnabled = true
            model.send("Find current information online.", showConversation: false)
            await finish(model)
            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.first)
            let tools = request["tools"] as? [[String: Any]] ?? []
            let search = try XCTUnwrap(tools.first { $0["type"] as? String == "web_search" })
            XCTAssertEqual(search["search_context_size"] as? String, "low")
            XCTAssertEqual(request["max_tool_calls"] as? Int, 1)
            XCTAssertTrue((request["include"] as? [String] ?? []).contains("web_search_call.action.sources"))
            XCTAssertNil(model.lastError)

            ScreenFixtureProtocol.configure([answer("Search is off")])
            model.webSearchEnabled = false
            model.send("Reply briefly.", showConversation: false)
            await finish(model)
            let disabled = try XCTUnwrap(ScreenFixtureProtocol.requests.first)
            XCTAssertFalse((disabled["tools"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "web_search" })
            XCTAssertFalse((disabled["include"] as? [String] ?? []).contains("web_search_call.action.sources"))
        }
    }

    @MainActor
    func testSpokenTerminalQuestionKeepsReleaseImageWithoutMagicWordsOrClosedLoop() async throws {
        let phrase = "Расскажи, какой код написан в терминале, который у меня сейчас открыт."
        XCTAssertFalse(AppModel.requestNeedsScreen(phrase), "This regression must bypass the old keyword filter")
        let snapshot = try makeSnapshot()
        XCTAssertNil(snapshot.gestureLoopBounds)
        var captures: [Bool] = []
        try await withModel(replies: [answer("Visible code")], capture: { pointing in
            captures.append(pointing)
            return snapshot
        }) { model in
            model.send(phrase, showConversation: false, inputOrigin: .voice)
            await finish(model)

            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 1)
            let first = try XCTUnwrap(requests.first)
            XCTAssertEqual(imageURLs(first), [snapshot.dataURL])
            XCTAssertEqual(captures, [true], "Keep the release image instead of recapturing after routing")
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.screenRequestMetrics["imageAttached"] as? Bool, true)
            XCTAssertEqual(model.screenRequestMetrics["origin"] as? String, "voice")
            XCTAssertEqual(model.screenRequestMetrics["capture"] as? String, "image attached to request")
        }
    }

    @MainActor
    func testTypedVisualQuestionCanRequestFreshScreenBeforeAnswering() async throws {
        let phrase = "Какой код в синем прямоугольнике?"
        XCTAssertFalse(AppModel.requestNeedsScreen(phrase))
        let snapshot = try makeSnapshot()
        var captures: [Bool] = []
        try await withModel(replies: [readScreenCall(), answer("Visible code")], capture: { pointing in
            captures.append(pointing)
            return snapshot
        }) { model in
            model.send(phrase, showConversation: false)
            await finish(model)

            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 2)
            guard requests.count == 2 else { return }
            XCTAssertTrue(imageURLs(requests[0]).isEmpty)
            XCTAssertTrue(toolNames(requests[0]).contains("read_screen"))
            XCTAssertEqual(imageURLs(requests[1]), [snapshot.dataURL])
            XCTAssertEqual(captures, [false])
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Visible code")
            XCTAssertEqual(model.screenRequestMetrics["onDemandCaptureCount"] as? Int, 1)
            XCTAssertEqual(model.screenRequestMetrics["imageAttached"] as? Bool, true)
        }
    }

    @MainActor
    func testOrdinaryTypedGreetingDoesNotCaptureOrSendAnImage() async throws {
        var captureCount = 0
        try await withModel(replies: [answer("Hello")], capture: { _ in
            captureCount += 1
            throw DesktopError.captureFailed
        }) { model in
            model.send("Привет", showConversation: false)
            await finish(model)

            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.first)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
            XCTAssertTrue(imageURLs(request).isEmpty)
            XCTAssertEqual(captureCount, 0)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Hello")
            XCTAssertEqual(model.screenRequestMetrics["imageAttached"] as? Bool, false)
        }
    }

    @MainActor
    func testDisabledScreenExplainsAppSettingWithoutRequestingMacPermissionOrCallingAPI() async throws {
        var captureCount = 0
        try await withModel(replies: [], capture: { _ in
            captureCount += 1
            throw DesktopError.captureFailed
        }) { model in
            model.screenEnabled = false
            model.send("Что на экране?", showConversation: false)
            await finish(model)

            XCTAssertTrue(ScreenFixtureProtocol.requests.isEmpty)
            XCTAssertEqual(captureCount, 0)
            let error = try XCTUnwrap(model.lastError)
            XCTAssertTrue(error.contains("Screen context is off in Doppiko"))
            XCTAssertTrue(error.contains("permission does not need to be granted again"))
        }
    }

    @MainActor
    func testFailedVoiceCaptureDoesNotSubmitATextOnlyRequestOrMisreportPermission() async throws {
        var captureCount = 0
        try await withModel(replies: [], capture: { _ in
            captureCount += 1
            throw DesktopError.captureFailed
        }) { model in
            model.send("Расскажи о текущем терминале", showConversation: false, inputOrigin: .voice)
            await finish(model)

            XCTAssertGreaterThan(captureCount, 0)
            XCTAssertTrue(ScreenFixtureProtocol.requests.isEmpty)
            XCTAssertEqual(model.lastError, "Could not capture the screen.")
            XCTAssertEqual(model.screenRequestMetrics["imageAttached"] as? Bool, false)
        }
    }

    @MainActor
    func testArtworkUsingAnOnscreenReferenceActuallyAttachesItsReference() async throws {
        let snapshot = try makeSnapshot()
        var captureCount = 0
        try await withModel(replies: [answer("Reference received")], capture: { _ in
            captureCount += 1
            return snapshot
        }) { model in
            model.send("Нарисуй рисунок по этому образцу на экране", showConversation: false)
            await finish(model)

            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.first)
            XCTAssertEqual(imageURLs(request), [snapshot.dataURL])
            XCTAssertEqual(captureCount, 1)
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testSpokenQuestionAboutAnExistingDrawingKeepsItsScreenImage() async throws {
        let phrase = "Что за рисунок я показываю?"
        XCTAssertFalse(AppModel.requestCreatesDrawing(phrase))
        let snapshot = try makeSnapshot()
        var captureCount = 0
        try await withModel(replies: [answer("Visible drawing")], capture: { _ in
            captureCount += 1
            return snapshot
        }) { model in
            model.send(phrase, showConversation: false, inputOrigin: .voice)
            await finish(model)

            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.first)
            XCTAssertEqual(imageURLs(request), [snapshot.dataURL])
            XCTAssertEqual(captureCount, 1)
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testTurningScreenOffDuringAPIRoundCancelsBeforeAnyLaterCapture() async throws {
        let snapshot = try makeSnapshot()
        var captureCount = 0
        try await withModel(replies: [readScreenCall(), answer("Must not continue")], capture: { _ in
            captureCount += 1
            return snapshot
        }) { model in
            let responseHeld = expectation(description: "First API request received; response is withheld")
            ScreenFixtureProtocol.holdNextResponse { responseHeld.fulfill() }
            model.send("Расскажи о текущем терминале", showConversation: false, inputOrigin: .voice)
            await fulfillment(of: [responseHeld], timeout: 2)
            XCTAssertTrue(model.isBusy)
            XCTAssertEqual(captureCount, 1)

            model.screenEnabled = false
            XCTAssertFalse(model.isBusy, "Revoking screen context must invalidate the active visual operation immediately")
            ScreenFixtureProtocol.releaseHeldResponse()
            await finish(model)

            XCTAssertEqual(captureCount, 1)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
            XCTAssertFalse(model.messages.contains { $0.text == "Must not continue" })
        }
    }

    @MainActor
    func testNewArtworkStillWorksWithDesktopScreenContextDisabled() async throws {
        var captureCount = 0
        try await withModel(replies: [answer("Artwork request received")], capture: { _ in
            captureCount += 1
            throw DesktopError.captureFailed
        }) { model in
            model.screenEnabled = false
            model.send("Нарисуй домик и солнце", showConversation: false)
            await finish(model)

            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.first)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
            XCTAssertTrue(imageURLs(request).isEmpty)
            XCTAssertFalse(toolNames(request).contains("read_screen"))
            XCTAssertEqual(captureCount, 0)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Artwork request received")
        }
    }

    @MainActor
    func testToolWorkflowCanContinuePastTwelveResponseRounds() async throws {
        let snapshot = try makeSnapshot()
        var captureCount = 0
        let replies = (0..<14).map { _ in readScreenCall() } + [answer("Finished after fourteen tool rounds")]
        try await withModel(replies: replies, capture: { _ in
            captureCount += 1
            return snapshot
        }) { model in
            model.send("Продолжай проверку до результата", showConversation: false)
            await finish(model)

            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 15)
            XCTAssertEqual(captureCount, 14)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Finished after fourteen tool rounds")
            XCTAssertEqual(model.screenRequestMetrics["onDemandCaptureCount"] as? Int, 14)
        }
    }

    @MainActor
    func testConversationContextSurvivesToolRoundsAndNewChatClearsIt() async throws {
        let snapshot = try makeSnapshot()
        try await withModel(replies: [answer("Saved"), readScreenCall(), answer("Ready"), answer("New chat")],
                            capture: { _ in snapshot }) { model in
            model.send("The project is CedarMap. Keep this name for later steps.", showConversation: false)
            await finish(model)
            model.send("Продолжим задачу", showConversation: false)
            await finish(model)

            let requests = ScreenFixtureProtocol.requests
            XCTAssertEqual(requests.count, 3)
            guard requests.count == 3 else { return }
            for request in requests.suffix(2) {
                let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
                XCTAssertTrue(json.contains("CedarMap"), "The previous task must survive the tool round")
                XCTAssertTrue(json.contains("Local conversation memory"))
            }
            let toolRound = String(decoding: try JSONSerialization.data(withJSONObject: requests[2]), as: UTF8.self)
            XCTAssertTrue(toolRound.contains("fresh image requested"))
            XCTAssertEqual(imageURLs(requests[2]), [snapshot.dataURL])

            model.newConversation()
            model.send("Привет", showConversation: false)
            await finish(model)
            let newRequest = try XCTUnwrap(ScreenFixtureProtocol.requests.last)
            let newJSON = String(decoding: try JSONSerialization.data(withJSONObject: newRequest), as: UTF8.self)
            XCTAssertFalse(newJSON.contains("CedarMap"), "A new chat must not inherit another conversation's memory")
            XCTAssertFalse(newJSON.contains("fresh image requested"))
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    func testVisualCheckpointRecallReturnsFullOriginalBeyondTheActionLogLimit() async throws {
        let snapshot = try makeSnapshot()
        let original = "  Original heading\n" + String(repeating:"Important detail; ",count:90) + "\nFinal line\t  "
        let remember: [String:Any] = ["id":"memory_fixture", "status":"completed",
            "usage":["input_tokens":100,"output_tokens":10], "output":[["type":"function_call", "status":"completed",
            "name":"edit_memory", "call_id":"remember_fixture", "arguments":String(decoding:try JSONSerialization.data(withJSONObject:
                ["action":"remember","target":"Document heading","before":original,"intended_after":"New title","before_is_complete":true]),as:UTF8.self)]]]
        try await withModel(replies:[readScreenCall(),remember,answer("Saved checkpoint")],capture:{ _ in snapshot }) { model in
            model.computerEnabled = true
            model.send("Поменяй заголовок",showConversation:false)
            await finish(model)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count,3)
            let request = try XCTUnwrap(ScreenFixtureProtocol.requests.last)
            let data = try JSONSerialization.data(withJSONObject:request)
            let text = String(decoding:data,as:UTF8.self)
            let pattern = "[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}"
            let range = try XCTUnwrap(text.range(of:pattern,options:.regularExpression))
            let checkpointID = String(text[range])
            let recall: [String:Any] = ["id":"memory_fixture", "status":"completed",
                "usage":["input_tokens":100,"output_tokens":10], "output":[["type":"function_call","status":"completed",
                "name":"edit_memory","call_id":"recall_fixture","arguments":"{\"action\":\"recall\",\"checkpoint_id\":\"" + checkpointID + "\"}"]]]
            ScreenFixtureProtocol.configure([recall,answer("Previous value found")])
            model.send("Верни прежний текст",showConversation:false)
            await finish(model)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count,2)
            let recalledRequest = try XCTUnwrap(ScreenFixtureProtocol.requests.last)
            func strings(_ value: Any) -> [String] {
                if let value = value as? String { return [value] }
                if let value = value as? [Any] { return value.flatMap(strings) }
                if let value = value as? [String:Any] { return value.values.flatMap(strings) }
                return []
            }
            let originals = strings(recalledRequest).compactMap { value -> String? in
                guard let object = try? JSONSerialization.jsonObject(with:Data(value.utf8)) as? [String:Any] else { return nil }
                return object["before"] as? String
            }
            XCTAssertTrue(originals.contains { $0.utf8.elementsEqual(original.utf8) },"Recall must survive the 400-character action log truncation")
            XCTAssertNil(model.lastError)
        }
    }

    /// Opt in explicitly: this exercises real elapsed time, without a real
    /// network, microphone, screen capture, or artificial production clock.
    @MainActor
    func testHeldResponseCanFinishAfterTheFormerSeventyFiveSecondDeadline() async throws {
        guard ProcessInfo.processInfo.environment["DOPPIKO_LONG_TASK_TEST"] == "1" else {
            throw XCTSkip("Set DOPPIKO_LONG_TASK_TEST=1 to run the 80-second transport regression")
        }
        var captureCount = 0
        try await withModel(replies: [answer("Completed after eighty seconds")], capture: { _ in
            captureCount += 1
            throw DesktopError.captureFailed
        }) { model in
            let responseHeld = expectation(description: "API response held before checking the old deadline")
            ScreenFixtureProtocol.holdNextResponse { responseHeld.fulfill() }
            model.send("Привет", showConversation: false)
            await fulfillment(of: [responseHeld], timeout: 2)
            XCTAssertEqual(model.mode, .thinking)

            try await Task.sleep(nanoseconds: 80_000_000_000)

            XCTAssertEqual(model.mode, .thinking, "An active request must not be stopped by the former 75-second task deadline")
            XCTAssertNil(model.lastError)
            XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
            XCTAssertEqual(captureCount, 0)
            ScreenFixtureProtocol.releaseHeldResponse()
            await finish(model)

            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Completed after eighty seconds")
            XCTAssertEqual(captureCount, 0)
        }
    }

    @MainActor
    func testApprovalWaitRequiresExplicitApprovalAndCanBeStopped() async throws {
        for approve in [true, false] {
            try await withModel(replies: [approvalCall(), answer("Continued after approval")], capture: { _ in
                throw DesktopError.captureFailed
            }) { model in
                model.send("Подготовь демонстрацию", showConversation: false)
                let deadline = Date().addingTimeInterval(2)
                while model.pendingApproval == nil && model.isBusy && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                XCTAssertEqual(try XCTUnwrap(model.pendingApproval), "Approve the synthetic test action?")
                XCTAssertTrue(model.isBusy)
                XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
                await Task.yield()
                XCTAssertNotNil(model.pendingApproval, "Waiting must not implicitly approve the action")

                if approve {
                    model.approvePendingAction()
                    await finish(model)
                    XCTAssertNil(model.pendingApproval)
                    XCTAssertNil(model.lastError)
                    XCTAssertEqual(ScreenFixtureProtocol.requests.count, 2)
                    XCTAssertEqual(model.messages.last?.text, "Continued after approval")
                } else {
                    model.stop()
                    XCTAssertNil(model.pendingApproval)
                    XCTAssertFalse(model.isBusy)
                    model.approvePendingAction() // A late approval must not revive stopped work.
                    await Task.yield()
                    await finish(model)
                    XCTAssertEqual(ScreenFixtureProtocol.requests.count, 1)
                    XCTAssertFalse(model.messages.contains { $0.text == "Continued after approval" })
                }
            }
        }
    }

    @MainActor
    private func withModel(replies: [[String:Any]], capture: @escaping (Bool) throws -> DesktopSnapshot,
                           workspace: DrawingWorkspace? = nil,
                           applicationAgent: ApplicationAgent? = nil,
                           desktopAction: (@MainActor ([String: Any], DesktopSnapshot) async throws -> String)? = nil,
                           sharingMessenger: (@MainActor (String) async throws -> SelectedImageDelivery.Messenger)? = nil,
                           body: @MainActor (AppModel) async throws -> Void) async throws {
        let suite = "ScreenRequestIntegrationTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let metadataKeys = ["doppiko.lastCommandRejection", "doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
        var saved: [String:Any] = [:]
        for key in metadataKeys { saved[key] = UserDefaults.standard.object(forKey: key) }
        ScreenFixtureProtocol.configure(replies)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 1800
        config.protocolClasses = [ScreenFixtureProtocol.self]
        let session = URLSession(configuration: config)
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "test-key" }, session: session)
        let model = AppModel(persistenceEnabled: false, userDefaults: defaults, networkEnabled: true,
                             client: client, screenCapture: capture, drawingWorkspace: workspace,
                             applicationAgent: applicationAgent, desktopAction: desktopAction, sharingMessenger:sharingMessenger)
        model.soundEnabled = false
        model.computerEnabled = false
        model.decisionsEnabled = false
        model.screenEnabled = true
        defer {
            model.stop()
            session.invalidateAndCancel()
            ScreenFixtureProtocol.discardHeldResponse()
            defaults.removePersistentDomain(forName: suite)
            for key in metadataKeys {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        try await body(model)
    }

    @MainActor
    private func finish(_ model: AppModel) async {
        let deadline = Date().addingTimeInterval(3)
        while model.isBusy && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.isBusy, "Mocked request should complete without waiting for a network service")
    }

    private func makeSnapshot(red: CGFloat = 0.1) throws -> DesktopSnapshot {
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: red, green: 0.3, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
        let image = try XCTUnwrap(context.makeImage())
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return DesktopSnapshot(jpegData: bytes as Data, width: 64, height: 40,
            displayBounds: CGRect(x: 0, y: 0, width: 64, height: 40), displayID: 1,
            cursor: CGPoint(x: 30, y: 20), trail: [
                PointerSample(x: 10, y: 10, elapsed: 0),
                PointerSample(x: 20, y: 15, elapsed: 0.1),
                PointerSample(x: 30, y: 20, elapsed: 0.2)
            ], capturedAt: Date())
    }

    private func answer(_ text: String) -> [String:Any] {
        ["id":"response_screen_fixture", "status":"completed",
         "usage":["input_tokens":100, "output_tokens":10],
         "output":[["type":"message", "status":"completed",
                    "content":[["type":"output_text", "text":text]]]]]
    }

    private func readScreenCall() -> [String:Any] {
        ["id":"response_screen_fixture", "status":"completed",
         "usage":["input_tokens":100, "output_tokens":10],
         "output":[["type":"function_call", "status":"completed", "name":"read_screen",
                    "call_id":"call_screen_fixture", "arguments":"{}"]]]
    }

    private func approvalCall() -> [String:Any] {
        ["id":"response_approval_fixture", "status":"completed",
         "usage":["input_tokens":100, "output_tokens":10],
         "output":[["type":"function_call", "status":"completed", "name":"request_confirmation",
                    "call_id":"call_approval_fixture", "arguments":"{\"reason\":\"Approve the synthetic test action?\"}"]]]
    }

    private func imageURLs(_ request: [String:Any]) -> [String] {
        let input = request["input"] as? [[String:Any]] ?? []
        return input.flatMap { $0["content"] as? [[String:Any]] ?? [] }
            .filter { $0["type"] as? String == "input_image" }
            .compactMap { $0["image_url"] as? String }
    }

    private func toolNames(_ request: [String:Any]) -> [String] {
        (request["tools"] as? [[String:Any]] ?? []).compactMap { $0["name"] as? String }
    }
}

/// Intercepts the entire API transport, so these regression tests cannot send
/// desktop pixels or credentials to a real service even if a request changes.
private final class ScreenFixtureProtocol: URLProtocol {
    private enum Delivery {
        case immediate([String:Any]), held((() -> Void)?), missing
    }
    private static let lock = NSLock()
    private static var replies: [[String:Any]] = []
    private static var received: [[String:Any]] = []
    private static var shouldHoldNext = false
    private static var onHeld: (() -> Void)?
    private static var heldResponse: (ScreenFixtureProtocol, [String:Any])?
    private var stopped = false

    static var requests: [[String:Any]] { lock.withLock { received } }
    static func configure(_ values: [[String:Any]]) {
        lock.withLock {
            replies = values; received = []
            shouldHoldNext = false; onHeld = nil; heldResponse = nil
        }
    }
    static func holdNextResponse(onHeld callback: @escaping () -> Void) {
        lock.withLock { shouldHoldNext = true; onHeld = callback }
    }
    static func releaseHeldResponse() {
        let held = lock.withLock { () -> (ScreenFixtureProtocol, [String:Any])? in
            let value = heldResponse
            heldResponse = nil
            return value
        }
        if let held { held.0.deliver(held.1) }
    }
    static func discardHeldResponse() {
        lock.withLock { shouldHoldNext = false; onHeld = nil; heldResponse = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = request.httpBody ?? readBodyStream()
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String:Any] ?? [:]
        let delivery = Self.lock.withLock { () -> Delivery in
            Self.received.append(payload)
            guard !Self.replies.isEmpty else { return .missing }
            let reply = Self.replies.removeFirst()
            if Self.shouldHoldNext {
                Self.shouldHoldNext = false
                Self.heldResponse = (self, reply)
                let callback = Self.onHeld
                Self.onHeld = nil
                return .held(callback)
            }
            return .immediate(reply)
        }
        switch delivery {
        case .immediate(let reply): deliver(reply)
        case .held(let callback): callback?()
        case .missing: client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        }
    }
    override func stopLoading() {
        Self.lock.withLock {
            stopped = true
            if Self.heldResponse?.0 === self { Self.heldResponse = nil }
        }
    }

    private func deliver(_ reply: [String:Any]) {
        guard !Self.lock.withLock({ stopped }) else { return }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type":"application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: reply) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBodyStream() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
