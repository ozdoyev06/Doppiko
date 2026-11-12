import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import Doppiko

final class ScreenRequestIntegrationTests: XCTestCase {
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
                           body: @MainActor (AppModel) async throws -> Void) async throws {
        let suite = "ScreenRequestIntegrationTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let metadataKeys = ["doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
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
                             client: client, screenCapture: capture)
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

    private func makeSnapshot() throws -> DesktopSnapshot {
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1))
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
