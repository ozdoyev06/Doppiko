import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Doppiko

final class AgentGameLoopTests: XCTestCase {
    private let request = "Играй в Motor Coast на этом экране, пока я не скажу стоп"
    private let premature = "Fixture premature Done: the whole game task is complete."

    @MainActor
    func testHeldInputAtStartWaitsLocallyThenControlsFromFreshFrame() async throws {
        try await withFixture(replies: [calls([gameCall("W"), gameCall("A")]), calls([gameCall("D")]),
                                        answer("Verified keyboard control")]) { model, game, captures in
            game.setPhysicalInput(true)
            model.send("Play Motor Coast for 0.2 seconds.", showConversation: false, inputOrigin: .voice)
            try await waitUntil { model.gamePausedForFocus }
            let before = captures.count
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(AgentGameProtocol.requests.count, 1)
            XCTAssertEqual(game.eventCount, 0)
            game.setPhysicalInput(false)
            try await waitUntil { game.held == [.d] }
            XCTAssertGreaterThan(captures.count, before)
            game.advance(3)
            await finish(model, advancing: game)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, "Verified keyboard control")
            XCTAssertEqual(game.downs(.w), 0)
            XCTAssertEqual(game.downs(.a), 0)
            XCTAssertTrue(game.held.isEmpty)
        }
    }

    @MainActor
    func testOpenThenStartPlayingUsesNewFrameBeforeFirstControl() async throws {
        let target = ApplicationCandidate(name: "Motor Coast", bundleID: "app.zanderrroff.motorcoast.mac",
            url: URL(fileURLWithPath: "/fixture/Motor Coast.app"))
        var launches = 0
        let apps = ApplicationAgent(catalog: { _ in [target] }, launcher: { candidate in
            launches += 1
            return ApplicationLaunchReceipt(name: candidate.name, bundleID: candidate.bundleID, url: candidate.url, processID: 42)
        })
        let launch: [String: Any] = ["type": "function_call", "name": "app_action", "call_id": "launch",
            "arguments": #"{"action":"launch","query":"MotorQuest"}"#]
        // The D input belongs to the pre-launch frame and must be discarded.
        try await withFixture(replies: [calls([launch, gameCall("D", bundle: target.bundleID)]), calls([gameCall("W", bundle: target.bundleID)]), answer("Игра управлялась три секунды.")],
                              applicationAgent: apps) { model, game, captures in
            model.send("Открой игру MotorQuest и начни играть на 3 секунды", showConversation: false, inputOrigin: .voice)
            await finish(model, advancing: game)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(launches, 1)
            XCTAssertEqual(game.downs(.d), 0)
            XCTAssertEqual(game.downs(.w), 1)
            XCTAssertTrue(game.held.isEmpty)
            let rounds = AgentGameProtocol.requests
            XCTAssertEqual(rounds.count, 3)
            guard rounds.count == 3 else { return }
            XCTAssertNil(rounds[0]["tool_choice"])
            XCTAssertNotEqual(imageURLs(rounds[0]), imageURLs(rounds[1]))
            XCTAssertGreaterThanOrEqual(captures.count, 2)
        }
    }

    @MainActor
    func testFocusLossPausesLocallyThenReplansFromFreshFrameWithoutReplayingLease() async throws {
        try await withFixture(replies: [calls([gameCall("W"), gameCall("A")]), calls([gameCall("D")]),
                                        answer("Verified resumed control")]) { model, game, captures in
            model.send("Play Motor Coast for 0.2 seconds.", showConversation: false, inputOrigin: .voice)
            try await waitUntil { game.held == [.w] }
            game.setForeground(99)
            game.advance(0.1)
            try await waitUntil { model.gamePausedForFocus }
            XCTAssertTrue(model.isBusy)
            XCTAssertTrue(game.held.isEmpty)
            let capturesWhilePaused = captures.count
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertEqual(AgentGameProtocol.requests.count, 1, "A focus pause must not spend model calls")
            XCTAssertEqual(captures.count, capturesWhilePaused)
            game.setForeground(42)
            await finish(model, advancing: game)
            XCTAssertNil(model.lastError)
            XCTAssertFalse(model.gamePausedForFocus)
            XCTAssertEqual(model.messages.last?.text, "Verified resumed control")
            XCTAssertEqual(game.downs(.w), 1, "The interrupted W lease must never replay")
            XCTAssertEqual(game.downs(.a), 0, "Discard remaining calls computed from the old frame")
            XCTAssertEqual(game.downs(.d), 1)
            XCTAssertTrue(game.held.isEmpty)
            let requests = AgentGameProtocol.requests
            XCTAssertEqual(requests.count, 3)
            XCTAssertNotEqual(imageURLs(requests[0]), imageURLs(requests[1]))
            XCTAssertTrue(allInputStrings(requests[1]).contains { $0.contains("choose a NEW plan") })
        }
    }

    @MainActor
    func testBackgroundGamePausesBeforeFirstKeyThenUsesOnlyANewPlanFromAFreshFrame() async throws {
        let spokenRequest = "Короче, твоя задача сейчас поиграть в Motor Coast, на трамплине дать газ"
        XCTAssertEqual(GameTaskContinuationPolicy.intent(for: spokenRequest), .objective)
        let plan = taskCall(["action": "plan", "steps": ["Apply the requested game control at the ramp and inspect the result"]], id: "focus_plan")
        let verified = taskCall(["action": "update", "step": 1, "status": "completed",
            "observation": "The fresh synthetic frame after the completed control lease shows the requested game outcome."], id: "focus_verified")
        try await withFixture(replies: [calls([plan, gameCall("W"), gameCall("A")]), calls([gameCall("D")]),
                                        calls([verified]), answer("Verified control after the game returned")], initialForeground: 99) { model, game, captures in
            model.send(spokenRequest, showConversation: false, inputOrigin: .voice)
            try await waitUntil { model.gamePausedForFocus }
            XCTAssertTrue(model.isBusy)
            XCTAssertNil(model.lastError)
            XCTAssertTrue(game.held.isEmpty)
            XCTAssertEqual(game.eventCount, 0, "The initial background plan must not post even one key transition")
            let pausedCaptures = captures.count
            let pausedReads = game.environmentReadCount
            // Observe real local polling instead of sleeping for an arbitrary
            // response delay: no HTTP or captures may occur while focus is away.
            try await waitUntil { game.environmentReadCount >= pausedReads + 2 }
            XCTAssertTrue(model.gamePausedForFocus)
            XCTAssertEqual(AgentGameProtocol.requests.count, 1)
            XCTAssertEqual(captures.count, pausedCaptures)
            XCTAssertEqual(game.eventCount, 0)
            game.setForeground(42)
            await finish(model, advancing: game)
            XCTAssertNil(model.lastError)
            XCTAssertFalse(model.gamePausedForFocus)
            XCTAssertEqual(model.messages.last?.text, "Verified control after the game returned")
            XCTAssertEqual(game.downs(.w), 0, "Never replay the old background lease")
            XCTAssertEqual(game.downs(.a), 0, "Discard the second call based on the old frame")
            XCTAssertEqual(game.downs(.d), 1)
            XCTAssertEqual(game.ups(.d), 1)
            XCTAssertTrue(game.held.isEmpty)
            let requests = AgentGameProtocol.requests
            XCTAssertEqual(requests.count, 4)
            guard requests.count == 4 else { return }
            XCTAssertFalse(imageURLs(requests[1]).isEmpty)
            XCTAssertNotEqual(imageURLs(requests[0]), imageURLs(requests[1]))
            XCTAssertNotEqual(imageURLs(requests[1]), imageURLs(requests[2]))
            XCTAssertTrue(allInputStrings(requests[1]).contains { $0.contains("choose a NEW plan") })
        }
    }

    @MainActor
    func testRepeatedReadOnlyGameStatusGetsOneRecoveryThenStopsWithoutInputOrFalseCompletion() async throws {
        let unusedSuccess = "Status-only fixture must never claim game success."
        let statusReplies = (0..<10).map { index in
            calls([["type": "function_call", "name": "game_input", "call_id": "status_\(index)",
                    "arguments": "{\"action\":\"status\"}"]])
        }
        var inspections = 0
        try await withFixture(replies: statusReplies + [answer(unusedSuccess)], uiInspection: { _ in
            inspections += 1
            return "Synthetic game controls are unchanged; no gameplay input has been delivered."
        }) { model, game, captures in
            model.send(request, showConversation: false, inputOrigin: .voice)
            await finish(model)
            XCTAssertTrue(game.held.isEmpty)
            XCTAssertEqual(game.eventCount, 0)
            XCTAssertEqual(inspections, 1, "Only one bounded recovery may inspect native controls")
            XCTAssertEqual(AgentGameProtocol.requests.count, 10, "Five status rounds, one local recovery, then five more rounds must stop")
            XCTAssertFalse(model.messages.contains { $0.text == unusedSuccess })
            let error = try XCTUnwrap(model.lastError)
            XCTAssertTrue(error.contains("fresh-state recovery") || error.contains("После проверки состояния игры"), error)
            XCTAssertNotEqual(model.taskDetail, "Done")
            XCTAssertNotEqual(model.taskDetail, "Готово")
            XCTAssertGreaterThan(captures.count, 1)
            let afterRecovery = try XCTUnwrap(AgentGameProtocol.requests.dropFirst(5).first)
            XCTAssertTrue(allInputStrings(afterRecovery).contains { $0.contains("Recovery required") })
        }
    }

    @MainActor
    func testStopDuringFocusPauseCannotResumeAfterGameReturns() async throws {
        try await withFixture(replies: [calls([gameCall("W")]), calls([gameCall("D")])]) { model, game, _ in
            model.send(request, showConversation: false, inputOrigin: .voice)
            try await waitUntil { game.held == [.w] }
            game.setForeground(99); game.advance(0.1)
            try await waitUntil { model.gamePausedForFocus }
            model.stop()
            game.setForeground(42)
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertFalse(model.isBusy)
            XCTAssertFalse(model.gamePausedForFocus)
            XCTAssertTrue(game.held.isEmpty)
            XCTAssertEqual(game.downs(.d), 0)
            XCTAssertEqual(AgentGameProtocol.requests.count, 1)
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    @MainActor
    func testRejectedTextRestoreCannotBecomeSuccessfulCompletionEvidence() async throws {
        let plan = taskCall(["action": "plan", "steps": ["Restore the earlier text"]], id: "restore_plan")
        let inspect: [String: Any] = ["type": "function_call", "name": "read_ui", "call_id": "restore_ui", "arguments": "{}"]
        let restore: [String: Any] = ["type": "function_call", "name": "edit_memory", "call_id": "restore_unknown",
            "arguments": #"{"action":"restore","checkpoint_id":"00000000-0000-0000-0000-000000000001"}"#]
        let claim = taskCall(["action": "update", "step": 1, "status": "completed",
                              "observation": "The previous text was restored."], id: "restore_claim")
        let blocker = "The requested earlier text has no saved checkpoint."
        let blocked = taskCall(["action": "update", "step": 1, "status": "blocked", "observation": blocker], id: "restore_blocked")
        // No independent post-action screenshot can supersede this refusal:
        // isolate the failed report itself as potential completion evidence.
        try await withFixture(replies: [calls([plan, inspect]), calls([restore]), calls([claim]),
                                        answer(premature), calls([blocked]), answer("Restore is blocked")],
                              screenEnabled: false, uiInspection: { _ in "Synthetic editable control is available." }) { model, _, captures in
            model.send("Restore the earlier text.", showConversation: false)
            await finish(model)
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == premature })
            XCTAssertTrue(model.lastError?.contains(blocker) == true)
            XCTAssertEqual(AgentGameProtocol.requests.count, 6)
            XCTAssertEqual(captures.count, 0)
            XCTAssertTrue(AgentGameProtocol.requests.flatMap(allInputStrings).contains {
                $0.contains("A fresh desktop image and computer access are required")
            })
        }
    }

    @MainActor
    func testOneCompletedLeaseCannotCommitPrematureGameCompletion() async throws {
        try await withFixture(replies: [calls([gameCall("W")]), answer(premature),
                                        answer(premature), answer(premature), answer(premature), answer(premature), answer(premature)]) { model, game, captures in
            model.send(request, showConversation: false, inputOrigin: .voice)
            await finish(model, advancing: game)
            XCTAssertTrue(game.held.isEmpty)
            XCTAssertEqual(game.downs(.w), 1)
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == premature },
                           "A short keyboard lease must not commit a false whole-task completion")
            XCTAssertGreaterThanOrEqual(AgentGameProtocol.requests.count, 3,
                                        "An empty final after one lease must actually re-enter the model loop")
            XCTAssertEqual(AgentGameProtocol.requests.count, 7,
                           "One bounded recovery separates the two groups of three premature finals")
            XCTAssertGreaterThanOrEqual(captures.count, 2)
            XCTAssertNotEqual(model.taskDetail, "Done")
            XCTAssertNotEqual(model.taskDetail, "Готово")
            XCTAssertFalse(model.messages.last?.text.isEmpty ?? true)
            let resumed = try XCTUnwrap(AgentGameProtocol.requests.dropFirst().last)
            XCTAssertTrue(allInputStrings(resumed).contains { $0.contains(request) })
        }
    }

    @MainActor
    func testSecondGamePlanCannotExecuteAgainstTheFirstPlansStaleFrame() async throws {
        try await withFixture(replies: [calls([gameCall("W"), gameCall("D")]), answer(premature),
                                        answer(premature), answer(premature)]) { model, game, captures in
            model.send(request, showConversation: false, inputOrigin: .voice)
            await finish(model, advancing: game)
            XCTAssertEqual(game.downs(.w), 1)
            XCTAssertEqual(game.downs(.d), 0,
                           "A second precomputed steering plan must be deferred until observation/replanning")
            XCTAssertTrue(game.held.isEmpty)
            XCTAssertGreaterThanOrEqual(captures.count, 2)
            let requests = AgentGameProtocol.requests
            let first = try XCTUnwrap(requests.first)
            let next = try XCTUnwrap(requests.dropFirst().first)
            XCTAssertNotEqual(imageURLs(first), imageURLs(next),
                              "The next model turn must inspect a genuinely new synthetic frame")
            XCTAssertFalse(imageURLs(next).isEmpty)
            XCTAssertTrue(allInputStrings(next).contains { $0.contains("input_lease") },
                          "The native report must reach the next model round rather than become a UI-only caption")
        }
    }

    @MainActor
    func testUserStopDuringGameLeaseReleasesKeysAndCannotResumeTheLoop() async throws {
        try await withFixture(replies: [calls([gameCall("W")]), answer("Must never be requested")]) { model, game, _ in
            model.send(request, showConversation: false, inputOrigin: .voice)
            let deadline = Date().addingTimeInterval(3)
            while game.held.isEmpty, model.isBusy, Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(game.held, [.w])
            XCTAssertTrue(model.isBusy)
            model.stop()
            await finish(model)
            XCTAssertTrue(game.held.isEmpty)
            XCTAssertEqual(game.ups(.w), 1)
            XCTAssertEqual(AgentGameProtocol.requests.count, 1)
            XCTAssertFalse(model.messages.contains { $0.text == "Must never be requested" })
        }
    }

    @MainActor
    func testCompletionWrittenBesideAnUnseenToolResultMustBeVerifiedInALaterRound() async throws {
        let premature = "Fixture premature completion before inspecting controls."
        let verified = "Verified: the application exposes the synthetic action control."
        let metadata = #"{"source":"offline native UI fixture","controls":[{"id":"synthetic-action","role":"AXButton","label":"Synthetic action","enabled":true}]}"#
        var inspections = 0
        let plan = taskCall(["action": "plan", "steps": ["Inspect the available action control"]], id: "plan")
        let read: [String: Any] = ["type": "function_call", "name": "read_ui", "call_id": "inspect", "arguments": "{}"]
        let unseen = taskCall(["action": "update", "step": 1, "status": "completed",
                               "observation": "The action control is available."], id: "unseen_completion")
        let observed = taskCall(["action": "update", "step": 1, "status": "completed",
                                 "observation": "The returned native fixture lists enabled AXButton synthetic-action."], id: "observed_completion")
        try await withFixture(replies: [calls([plan, read, unseen]), answer(premature),
                                        calls([observed]), answer(verified)], screenEnabled: false,
                              uiInspection: { snapshot in
            inspections += 1
            XCTAssertNil(snapshot)
            return metadata
        }) { model, game, captures in
            model.send("Summarize the available controls.", showConversation: false)
            await finish(model)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(inspections, 1)
            XCTAssertEqual(captures.count, 0, "A native UI-only task must not force a screenshot to continue")
            XCTAssertTrue(game.held.isEmpty)
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == premature },
                           "A completion authored in the same reply as read_ui has not inspected that result")
            XCTAssertEqual(model.messages.last?.text, verified)
            let requests = AgentGameProtocol.requests
            XCTAssertEqual(requests.count, 4)
            XCTAssertTrue(requests.allSatisfy { imageURLs($0).isEmpty })
            XCTAssertTrue(allInputStrings(try XCTUnwrap(requests.dropFirst().first)).contains {
                $0.contains("synthetic-action")
            }, "The complete control metadata must reach the model before its verified update")
        }
    }

    @MainActor
    private func withFixture(replies: [[String: Any]], screenEnabled: Bool = true, initialForeground: pid_t = 42,
                             applicationAgent: ApplicationAgent? = nil,
                             uiInspection: (@MainActor (DesktopSnapshot?) async throws -> String)? = nil,
                             body: @MainActor (AppModel, AgentGameInputFixture, AgentGameCaptures) async throws -> Void) async throws {
        let suite = "Doppiko.AgentGameLoop.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let metadata = ["doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
        var saved: [String: Any] = [:]
        for key in metadata { saved[key] = UserDefaults.standard.object(forKey: key) }
        AgentGameProtocol.configure(replies)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgentGameProtocol.self]
        let session = URLSession(configuration: configuration)
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "offline-game-fixture-key" }, session: session)
        let fake = AgentGameInputFixture()
        fake.setForeground(initialForeground)
        let controller = GameInputController(io: .init(send: { fake.send($0, down: $1) },
            environment: { _ in fake.readEnvironment() }), resolveTarget: { bundle, _ in
                ["test.foreground.game", "app.zanderrroff.motorcoast.mac"].contains(bundle) ? 42 : nil
            }, clock: { fake.now }, automaticallySchedules: false)
        fake.controller = controller
        let captures = AgentGameCaptures()
        let model = AppModel(persistenceEnabled: false, storageURL: directory.appendingPathComponent("history.json"),
            userDefaults: defaults, networkEnabled: true, client: client, screenCapture: { _ in try captures.capture() },
            gameInputController: controller, applicationAgent: applicationAgent, uiInspection: uiInspection)
        model.screenEnabled = screenEnabled
        model.computerEnabled = true
        model.soundEnabled = false
        model.webSearchEnabled = false
        model.decisionsEnabled = false
        model.isKeyConfigured = true // Never read or write the user's keychain.
        defer {
            model.shutdown()
            controller.stop()
            session.invalidateAndCancel()
            AgentGameProtocol.configure([])
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            for key in metadata {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        try await body(model, fake, captures)
    }

    @MainActor
    private func finish(_ model: AppModel, advancing game: AgentGameInputFixture? = nil) async {
        let deadline = Date().addingTimeInterval(5)
        while model.isBusy, Date() < deadline {
            if let game, !game.held.isEmpty { game.advance(3) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(model.isBusy, "The fully intercepted game task must stop or finish without any external service")
    }

    private func gameCall(_ key: String, bundle: String = "test.foreground.game") -> [String: Any] {
        let arguments: [String: Any] = ["action": "perform", "targetBundleID": bundle,
            "roles": [["role": key == "D" ? "steering" : "speed", "keys": [key], "durationSeconds": 3]]]
        return ["type": "function_call", "name": "game_input", "call_id": "game_\(key)",
            "arguments": String(data: try! JSONSerialization.data(withJSONObject: arguments), encoding: .utf8)!]
    }
    private func calls(_ output: [[String: Any]]) -> [String: Any] {
        ["id": "offline_game_calls", "status": "completed", "usage": ["input_tokens": 20, "output_tokens": 10], "output": output]
    }
    private func taskCall(_ arguments: [String: Any], id: String) -> [String: Any] {
        ["type": "function_call", "name": "task_state", "call_id": id,
         "arguments": String(data: try! JSONSerialization.data(withJSONObject: arguments), encoding: .utf8)!]
    }
    private func answer(_ text: String) -> [String: Any] {
        calls([["type": "message", "phase": "final_answer", "status": "completed",
                "content": [["type": "output_text", "text": text]]]])
    }
    private func imageURLs(_ payload: [String: Any]) -> [String] {
        (payload["input"] as? [[String: Any]] ?? []).flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "input_image" }.compactMap { $0["image_url"] as? String }
    }
    private func allInputStrings(_ payload: [String: Any]) -> [String] {
        var pending: [Any] = [payload["input"] ?? []], strings: [String] = []
        while let item = pending.popLast() {
            if let string = item as? String { strings.append(string) }
            else if let array = item as? [Any] { pending.append(contentsOf: array) }
            else if let object = item as? [String: Any] { pending.append(contentsOf: object.values) }
        }
        return strings
    }
}

private final class AgentGameInputFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 100
    private var frontmost: pid_t = 42
    private var keys: Set<GameInputKey> = []
    private var events: [(GameInputKey, Bool)] = []
    private var physicalInput = false
    func setPhysicalInput(_ value: Bool) { lock.withLock { physicalInput = value } }
    private var environmentReads = 0
    @MainActor weak var controller: GameInputController?
    var now: TimeInterval { lock.withLock { time } }
    var foreground: pid_t { lock.withLock { frontmost } }
    func setForeground(_ pid: pid_t) { lock.withLock { frontmost = pid } }
    var held: Set<GameInputKey> { lock.withLock { keys } }
    var eventCount: Int { lock.withLock { events.count } }
    var environmentReadCount: Int { lock.withLock { environmentReads } }
    func readEnvironment() -> GameInputEnvironment {
        lock.withLock { environmentReads += 1; return .init(frontmostPID: frontmost, otherPhysicalKeysHeld: physicalInput) }
    }
    func send(_ key: GameInputKey, down: Bool) {
        lock.withLock {
            events.append((key, down))
            if down { keys.insert(key) } else { keys.remove(key) }
        }
    }
    func downs(_ key: GameInputKey) -> Int { lock.withLock { events.filter { $0.0 == key && $0.1 }.count } }
    func ups(_ key: GameInputKey) -> Int { lock.withLock { events.filter { $0.0 == key && !$0.1 }.count } }
    @MainActor func advance(_ seconds: TimeInterval) {
        lock.withLock { time += seconds }
        controller?.pollForTesting()
    }
}

@MainActor
private final class AgentGameCaptures {
    private(set) var count = 0
    func capture() throws -> DesktopSnapshot {
        count += 1
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: CGFloat(count % 8) / 8, green: 0.3, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return DesktopSnapshot(jpegData: data as Data, width: 64, height: 40,
            displayBounds: CGRect(x: 0, y: 0, width: 64, height: 40), displayID: 1,
            cursor: CGPoint(x: 20, y: 20), trail: [], capturedAt: Date())
    }
}

/// Claims every URL, so a missing fixture response fails locally instead of
/// falling through to a real service, model request, or audio endpoint.
private final class AgentGameProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var replies: [[String: Any]] = []
    private static var payloads: [[String: Any]] = []
    static var requests: [[String: Any]] { lock.withLock { payloads } }
    static func configure(_ values: [[String: Any]]) { lock.withLock { replies = values; payloads = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let body = request.httpBody ?? readBody()
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let reply = Self.lock.withLock { () -> [String: Any]? in
            Self.payloads.append(payload)
            return Self.replies.isEmpty ? nil : Self.replies.removeFirst()
        }
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: reply) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    private func readBody() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable, data.count < 2_000_000 {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
