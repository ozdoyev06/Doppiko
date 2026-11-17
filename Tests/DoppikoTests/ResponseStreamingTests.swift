import Foundation
import XCTest
@testable import Doppiko

final class ResponseStreamingTests: XCTestCase {
    @MainActor
    func testOutputLossBeforeFirstAudioIsReportedAndDoesNotRegenerateSpeech() async throws {
        try await withClient([.json(answer("Привет!"))]) { client, _ in
            let output = StreamingSpeechOutputFixture()
            var synthesisCount = 0
            let model = AppModel(persistenceEnabled: false, networkEnabled: true,
                                 client: client, speechOutput: output, speechSynthesizer: { _, _, callback in
                synthesisCount += 1
                output.simulateRouteGap()
                output.finishError = StreamedSpeechError.outputStopped
                callback(Data([0, 0]))
                return Data([0, 0])
            })
            model.profile.language = .russian
            model.soundEnabled = true; model.screenEnabled = false
            model.computerEnabled = false; model.decisionsEnabled = false
            model.isKeyConfigured = true
            defer { model.stop() }
            model.send("Привет, проверка.", showConversation: false)
            let deadline = Date().addingTimeInterval(3)
            while model.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.isBusy)
            XCTAssertEqual(synthesisCount, 1)
            XCTAssertFalse(output.receivedAudio)
            XCTAssertEqual(output.finishCount, 1)
            XCTAssertTrue(model.lastError?.contains("динамики или наушники") == true)
            XCTAssertEqual(model.messages.last?.text, "Привет!")
        }
    }

    @MainActor
    func testAppModelWaitsForOutputFinishAcrossATemporaryRouteGap() async throws {
        try await withClient([.json(answer("Проверка завершена."))]) { client, _ in
            let output = StreamingSpeechOutputFixture()
            var synthesisCount = 0
            let model = AppModel(persistenceEnabled: false, networkEnabled: true,
                                 client: client, speechOutput: output, speechSynthesizer: { _, _, callback in
                synthesisCount += 1
                callback(Data([0, 0]))
                output.simulateRouteGap()
                return Data([0, 0])
            })
            model.soundEnabled = true; model.screenEnabled = false
            model.computerEnabled = false; model.decisionsEnabled = false
            model.isKeyConfigured = true
            defer { model.stop() }
            model.send("Проверка микрофона", showConversation: false)
            let deadline = Date().addingTimeInterval(3)
            while model.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.isBusy)
            XCTAssertNil(model.lastError, "Temporary readiness is not a terminal playback result")
            XCTAssertEqual(synthesisCount, 1)
            XCTAssertEqual(output.finishCount, 1, "The output's asynchronous finish owns route recovery")
            XCTAssertEqual(model.messages.last?.text, "Проверка завершена.")
        }
    }

    private static let input: [[String: Any]] = [["role": "user", "content": "Hi"]]
    private static let webTool: [[String: Any]] = [["type": "web_search", "search_context_size": "low"]]
    private func answer(_ text: String = "Hello", actions: [String] = []) -> [String: Any] {
        let searches: [[String: Any]] = actions.enumerated().map { index, action in
            ["type": "web_search_call", "id": "search_\(index)", "status": "completed", "action": ["type": action]]
        }
        return ["id": "stream_fixture", "status": "completed", "usage": ["input_tokens": 100, "output_tokens": 10],
                "output": searches + [["type": "message", "phase": "final_answer", "status": "completed",
                                         "content": [["type": "output_text", "text": text]]]]]
    }
    private func added(_ index: Int = 0, phase: String = "final_answer") -> [String: Any] {
        ["type": "response.output_item.added", "output_index": index, "item": ["type": "message", "phase": phase]]
    }
    private func delta(_ value: String, index: Int = 0) -> [String: Any] {
        ["type": "response.output_text.delta", "output_index": index, "content_index": 0, "delta": value]
    }
    private func wire(_ events: [[String: Any]]) throws -> Data {
        var data = Data(": keepalive\r\n\r\n".utf8)
        for event in events {
            data.append(Data("event: response\r\ndata: ".utf8))
            data.append(try JSONSerialization.data(withJSONObject: event))
            data.append(Data("\r\n\r\n".utf8))
        }
        return data
    }
    private func accumulate(_ events: [[String: Any]]) throws -> (ResponseStreamAccumulator, [String]) {
        var framer = ResponseByteLineFramer(), stream = ResponseStreamAccumulator()
        var previews: [String] = []
        for byte in try wire(events) {
            if let line = try framer.consume(byte: byte), let preview = try stream.consume(line: line) { previews.append(preview) }
        }
        return (stream, previews)
    }

    func testByteFramingPreservesSplitUnicodeAndFullAccumulatedPreview() throws {
        let final = answer("Hi 🙂 Привет")
        let (stream, previews) = try accumulate([added(), delta("Hi "), delta("🙂 "), delta("Привет"),
                                                ["type": "response.completed", "response": final]])
        XCTAssertEqual(previews, ["Hi ", "Hi 🙂 ", "Hi 🙂 Привет"])
        XCTAssertEqual(try AIResponseDecoder.decode(stream.finish()).text, "Hi 🙂 Привет")
    }

    func testCommentaryUnknownItemsAndFunctionArgumentDeltasNeverBecomeAnswerText() throws {
        let (stream, previews) = try accumulate([
            delta("Unknown output"), added(0, phase: "commentary"), delta("Private plan"),
            ["type": "response.output_item.added", "output_index": 1, "item": ["type": "function_call"]],
            ["type": "response.function_call_arguments.delta", "output_index": 1, "delta": "{\"action\":\"click\"}"],
            added(2), delta("Final", index: 2), ["type": "response.completed", "response": answer("Final")]])
        XCTAssertEqual(previews, ["Final"])
        XCTAssertEqual(try AIResponseDecoder.decode(stream.finish()).text, "Final")
    }

    func testTextDoneWithoutCompletedEnvelopeIsNeverAuthoritative() throws {
        let (stream, _) = try accumulate([added(), delta("Partial"), ["type": "response.output_text.done", "text": "Partial"]])
        XCTAssertThrowsError(try stream.finish())
    }

    func testOptionalPhaseStreamsProvisionalTextAndLateCommentaryIsNeverCommitted() throws {
        var final = answer("Final answer")
        var output = final["output"] as? [[String: Any]] ?? []
        output.insert(["type": "message", "phase": "commentary", "status": "completed",
                       "content": [["type": "output_text", "text": "Public progress update"]]], at: 0)
        final["output"] = output
        let (stream, previews) = try accumulate([
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "message"]],
            delta("Public progress update"),
            ["type": "response.output_item.done", "output_index": 0, "item": ["type": "message", "phase": "commentary"]],
            added(1), delta("Final answer", index: 1), ["type": "response.completed", "response": final]])
        XCTAssertEqual(previews, ["Public progress update", "", "Final answer"])
        XCTAssertEqual(try AIResponseDecoder.decode(stream.finish()).text, "Final answer")
    }

    func testUnphasedAssistantMessageStreamsBeforeAnyDoneEvent() throws {
        let (stream, previews) = try accumulate([
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "message"]],
            delta("Hello"), delta(" world")])
        XCTAssertEqual(previews, ["Hello", "Hello world"])
        XCTAssertEqual(stream.text, "Hello world")
        XCTAssertThrowsError(try stream.finish(), "Preview remains uncommitted without a completed envelope")
    }

    func testPublicSpeechRequiresMessageClassificationAndNeverReadsReasoningOrToolArguments() throws {
        let (result, _) = try accumulate([
            delta("Unclassified text must stay silent."),
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "reasoning"]],
            delta("Hidden reasoning must stay silent."),
            ["type": "response.reasoning_summary_text.delta", "output_index": 0, "delta": "Reasoning summary"],
            ["type": "response.output_item.added", "output_index": 1, "item": ["type": "function_call"]],
            ["type": "response.function_call_arguments.delta", "output_index": 1, "delta": "private arguments"],
            ["type": "response.output_item.added", "output_index": 2, "item": ["id": "public", "type": "message"]],
            delta("I will inspect the selected window.", index: 2),
            ["type": "response.output_item.done", "output_index": 2,
             "item": ["id": "public", "type": "message", "phase": "commentary"]],
            ["type": "response.output_item.added", "output_index": 3, "item": ["type": "message", "phase": "unsupported"]],
            delta("An unsupported phase must stay silent.", index: 3)])
        var stream = result
        let updates = stream.takePublicSpeechUpdates()
        XCTAssertEqual(updates.map(\.text), ["I will inspect the selected window.", "I will inspect the selected window."])
        XCTAssertEqual(updates.map(\.phase), [.unphased, .commentary])
        XCTAssertEqual(updates.map(\.isItemComplete), [false, true])
        XCTAssertEqual(Set(updates.map(\.requestID)).count, 1)
        XCTAssertEqual(Set(updates.map(\.itemID)), ["public"])
        XCTAssertTrue(stream.takePublicSpeechUpdates().isEmpty)
    }

    func testCompletedPublicItemCarriesRewrittenTextForSpeechCancellation() throws {
        let (result, _) = try accumulate([
            added(), delta("The selected label is December."),
            ["type": "response.output_item.done", "output_index": 0,
             "item": ["type": "message", "phase": "final_answer", "content": [
                ["type": "output_text", "text": "The selected label is November."]]]]])
        var stream = result
        let updates = stream.takePublicSpeechUpdates()
        XCTAssertEqual(updates.last?.text, "The selected label is November.")
        XCTAssertEqual(updates.last?.isItemComplete, true)
    }

    @MainActor
    func testPublicPreviewStaysSilentAndFinalUsesOneSpeechRequest() async throws {
        let first = "The answer is forty-two."
        let final = first + " More detail is available here."
        let prefix = try wire([
            ["type": "response.output_item.added", "output_index": 0, "item": ["id": "public", "type": "message"]],
            delta(first)])
        let suffix = try wire([delta(" More detail is available here."), ["type": "response.completed", "response": answer(final)]])
        try await withClient([.holdStream(prefix)]) { client, _ in
            var spoken: [String] = []
            var voices: [String] = []
            var chunks: [Data] = []
            var captions: [String] = []
            var previews: [String] = []
            var publicPreviews: [AISpeechTextUpdate] = []
            let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "cedar", synthesize: { text, voice, callback in
                spoken.append(text)
                voices.append(voice)
                callback(Data([0, 0]))
                return Data([0, 0])
            }, onPCM: { bytes, _ in chunks.append(bytes) }, onUtteranceReady: { captions.append($0) })
            var completed = false
            let operation = Task { @MainActor in
                let reply = try await client.respond(input: Self.input, onTextDelta: { previews.append($0) }, onPublicSpeech: {
                    publicPreviews.append($0)
                    coordinator.receive($0)
                })
                completed = true
                return reply
            }
            defer { operation.cancel(); coordinator.cancel(); ResponseStreamProtocol.finishHeld(with: Data()) }
            let deadline = Date().addingTimeInterval(1)
            while !publicPreviews.contains(where: { $0.text == first }) || previews.last != first {
                guard Date() < deadline else { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            await Task.yield()
            XCTAssertEqual(previews.last, first, "The public preview must arrive while the stream is held")
            XCTAssertTrue(publicPreviews.contains { $0.text == first })
            XCTAssertFalse(completed, "The real Responses stream is deliberately still open")
            XCTAssertTrue(spoken.isEmpty, "Public previews must not start a synthesis request")
            XCTAssertTrue(voices.isEmpty)
            XCTAssertTrue(chunks.isEmpty)
            XCTAssertTrue(captions.isEmpty)
            XCTAssertEqual(coordinator.utteranceCount, 0)
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(ResponseStreamProtocol.requests.first?["stream"] as? Bool, true)
            ResponseStreamProtocol.finishHeld(with: suffix)
            let reply = try await operation.value
            XCTAssertEqual(reply.text, final)
            XCTAssertTrue(spoken.isEmpty, "Only explicit acceptance of the final answer starts speech")
            await coordinator.finalize(reply.text)
            await coordinator.finalize(reply.text)
            XCTAssertEqual(spoken, [final])
            XCTAssertEqual(voices, ["cedar"])
            XCTAssertEqual(chunks, [Data([0, 0])])
            XCTAssertEqual(captions, [final])
            XCTAssertEqual(coordinator.utteranceCount, 1)
            XCTAssertEqual(coordinator.spokenText, final)
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1, "Final synthesis must not request another model answer")
        }
    }

    @MainActor
    func testAppModelSynthesizesOneAcceptedFinalWithTheOperationsOriginalVoice() async throws {
        let first = "The answer is forty-two."
        let final = first + " More detail is available here."
        let prefix = try wire([
            ["type": "response.output_item.added", "output_index": 0,
             "item": ["id": "public", "type": "message", "phase": "final_answer"]], delta(first)])
        let suffix = try wire([delta(" More detail is available here."), ["type": "response.completed", "response": answer(final)]])
        let suite = "AppModelStreamedSpeech.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var unexpectedSockets = 0
        try await withClient([.holdStream(prefix)], speechSocketFactory: { _ in
            // Even a regression in preparation cannot open an external socket.
            unexpectedSockets += 1
            return ForbiddenStreamingSpeechSocket()
        }) { client, _ in
            let output = StreamingSpeechOutputFixture()
            var utterances: [String] = []
            var voices: [String] = []
            let model = AppModel(persistenceEnabled: false, userDefaults: defaults, networkEnabled: true,
                                 client: client, speechOutput: output, speechSynthesizer: { text, voice, callback in
                utterances.append(text)
                voices.append(voice)
                callback(Data([0, 0]))
                return Data([0, 0])
            })
            model.soundEnabled = true
            model.screenEnabled = false
            model.computerEnabled = false
            model.decisionsEnabled = false
            model.isKeyConfigured = true // Fake provider; never inspect the real keychain.
            model.selectedVoice = "cedar"
            defer { model.stop(); ResponseStreamProtocol.finishHeld(with: Data()) }
            model.send("Tell me the answer.", showConversation: false)
            let previewDeadline = Date().addingTimeInterval(3)
            while model.streamingReply != first, Date() < previewDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            await Task.yield()
            XCTAssertEqual(model.streamingReply, first, "The public preview must be visible before final delivery")
            XCTAssertTrue(model.isBusy)
            XCTAssertNil(model.lastError)
            XCTAssertTrue(utterances.isEmpty, "A displayed preview must not generate TTS")
            XCTAssertTrue(voices.isEmpty)
            XCTAssertTrue(output.captions.isEmpty)
            XCTAssertTrue(output.chunks.isEmpty)
            XCTAssertFalse(model.speechIsPlaying)
            XCTAssertEqual(model.latencyMetrics["finalAnswerSeconds"], 0,
                           "A streamed preview is not an accepted final answer")
            XCTAssertEqual(model.latencyMetrics["synthesisFirstPCMSeconds"], 0)
            XCTAssertEqual(model.latencyMetrics["firstPCMToPlaybackSeconds"], 0)
            XCTAssertFalse(model.messages.contains { $0.role == .assistant && $0.text == final })
            XCTAssertEqual(output.beginCount, 1, "The output graph may warm without synthesizing or playing audio")
            XCTAssertEqual(output.finishCount, 0)
            XCTAssertEqual(unexpectedSockets, 0)
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            // The operation keeps its initial voice even if preferences change before final TTS.
            model.selectedVoice = "ash"
            XCTAssertEqual(model.selectedVoice, "ash")
            ResponseStreamProtocol.finishHeld(with: suffix)
            let finishDeadline = Date().addingTimeInterval(3)
            while model.isBusy, Date() < finishDeadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(model.isBusy)
            XCTAssertNil(model.lastError)
            XCTAssertEqual(model.messages.last?.text, final)
            XCTAssertEqual(utterances, [final])
            XCTAssertEqual(voices, ["cedar"])
            XCTAssertEqual(model.selectedVoice, "ash", "Capturing the operation's voice must not reset the preference")
            XCTAssertEqual(output.chunks, [Data([0, 0])])
            XCTAssertLessThanOrEqual(utterances.reduce(0) { $0 + $1.count }, 320)
            XCTAssertEqual(output.beginCount, 1)
            XCTAssertEqual(output.finishCount, 1)
            XCTAssertEqual(output.captions, [final])
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(unexpectedSockets, 0)
            XCTAssertGreaterThan(try XCTUnwrap(model.latencyMetrics["finalAnswerSeconds"]), 0)
            XCTAssertNotNil(model.latencyMetrics["synthesisFirstPCMSeconds"])
            XCTAssertNotNil(model.latencyMetrics["firstPCMToPlaybackSeconds"])
            // Starting another operation clears the prior answer's stages,
            // even before that operation receives any model or audio bytes.
            model.send("Hello", showConversation: false)
            XCTAssertEqual(model.latencyMetrics["finalAnswerSeconds"], 0)
            XCTAssertEqual(model.latencyMetrics["synthesisFirstPCMSeconds"], 0)
            XCTAssertEqual(model.latencyMetrics["firstPCMToPlaybackSeconds"], 0)
            model.stop()
        }
    }

    func testIncompleteEnvelopeWithEarlierValidToolCallDoesNotReturnAnyExecutableCalls() throws {
        let response: [String: Any] = ["status": "incomplete", "incomplete_details": ["reason": "max_output_tokens"],
            "output": [["type": "function_call", "name": "desktop_action", "call_id": "valid", "arguments": "{\"action\":\"click\"}"],
                       ["type": "function_call", "name": "desktop_action", "call_id": "partial", "arguments": "{\"action\":"]]]
        let (stream, _) = try accumulate([["type": "response.incomplete", "response": response]])
        XCTAssertThrowsError(try AIResponseDecoder.decode(stream.finish())) { error in
            guard case OpenAIError.responseOutputLimit = error else { return XCTFail("Expected incomplete response") }
        }
    }

    func testCitationsAreSafeClickableAndPreserveLiteralUnicodeText() throws {
        var response = answer("🙂 Evidence")
        response["output"] = [["type": "message", "status": "completed", "content": [["type": "output_text", "text": "🙂 Evidence",
            "annotations": [["type": "url_citation", "start_index": 2, "end_index": 10, "url": "https://example.com/source", "title": "Source"],
                            ["type": "url_citation", "start_index": 0, "end_index": 1, "url": "javascript:alert(1)", "title": "Unsafe"]]]]]]
        let reply = try AIResponseDecoder.decode(response)
        XCTAssertEqual(reply.citations.count, 1)
        let rendered = AICitation.attributedText(reply.text, citations: reply.citations)
        XCTAssertEqual(String(rendered.characters), "🙂 Evidence [1]")
        XCTAssertEqual(rendered.runs.compactMap { $0.link }.first?.absoluteString, "https://example.com/source")
        let literal = AICitation.attributedText("[literal](file:///secret) 🙂", citations: [
            .init(url: "https://example.com", title: "Fallback", startIndex: -1, endIndex: Int.max),
            .init(url: "file:///secret", title: "Unsafe", startIndex: 0, endIndex: 0)])
        XCTAssertEqual(String(literal.characters), "[literal](file:///secret) 🙂 [1]")
        XCTAssertEqual(literal.runs.compactMap { $0.link }.count, 1)
        let family = "👨‍👩‍👧‍👦 family"
        let familyLink = AICitation.attributedText(family, citations: [
            .init(url: "https://example.com", title: "Family", startIndex: 0, endIndex: 1)])
        XCTAssertEqual(String(familyLink.characters), "👨‍👩‍👧‍👦 [1] family")
    }

    @MainActor
    func testWebSearchChargesOnlySearchActions() {
        let response = answer(actions: ["search", "open_page", "find_in_page", "search"])
        XCTAssertEqual(AIWebSearchPricing.counts(in: response).search, 2)
        XCTAssertEqual(AIWebSearchPricing.counts(in: response).uncertain, 0)
        XCTAssertEqual(AIWebSearchPricing.searchCallUSD, 0.01)
        XCTAssertGreaterThan(OpenAIClient.reservationEstimate(input: Self.input, tools: Self.webTool, instructions: ""),
                             OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "") + 0.01)
    }

    @MainActor
    func testJSONWebSearchUsesCompatibleDefaultReasoningAndRefundsUnusedSearchReserve() async throws {
        let nano = OpenAIClient.model.hasPrefix("gpt-5-nano")
        for requestedLimit in [nil, 256] as [Int?] {
            try await withClient([.json(answer())]) { client, ledger in
                let reserve = OpenAIClient.reservationEstimate(input: Self.input, tools: Self.webTool,
                                                               instructions: "", maxOutputTokens: requestedLimit)
                if nano {
                    XCTAssertEqual(reserve, OpenAIClient.reservationEstimate(input: Self.input, tools: Self.webTool,
                        instructions: "", reasoningEffort: "low", maxOutputTokens: requestedLimit), accuracy: 0.00000001)
                }
                let reply = try await client.respond(input: Self.input, tools: Self.webTool,
                                                     maxOutputTokens: requestedLimit)
                XCTAssertEqual(reply.text, "Hello")
                XCTAssertEqual(ResponseStreamProtocol.requests.count, 1, "Compatibility must not regenerate the answer")
                let request = try XCTUnwrap(ResponseStreamProtocol.requests.first)
                XCTAssertEqual(request["model"] as? String, OpenAIClient.model, "Never switch models to enable a tool")
                XCTAssertEqual((request["tools"] as? [[String: Any]])?.first?["type"] as? String, "web_search")
                XCTAssertEqual((request["reasoning"] as? [String: Any])?["effort"] as? String, nano ? "low" : "none")
                XCTAssertEqual(request["max_output_tokens"] as? Int, requestedLimit ?? (nano ? 1600 : 800))
                XCTAssertEqual(request["max_tool_calls"] as? Int, 1)
                XCTAssertEqual(request["store"] as? Bool, false)
                XCTAssertNil(request["stream"])
                XCTAssertEqual(reply.searchCallCount, 0)
                XCTAssertEqual(reply.usage.inputTokens, 100)
                XCTAssertEqual(reply.usage.outputTokens, 10)
                XCTAssertGreaterThan(reserve, reply.usage.estimatedCost + AIWebSearchPricing.searchCallUSD)
                XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost, accuracy: 0.00000001,
                               "Offering search must not charge an unused search fee or retain its reserve")
            }
        }
    }

    @MainActor
    func testSSEWebSearchUsesCompatibleDefaultReasoningAndPreservesExplicitOutputLimit() async throws {
        let nano = OpenAIClient.model.hasPrefix("gpt-5-nano")
        let body = try wire([added(), delta("Hello"), ["type": "response.completed", "response": answer()]])
        for requestedLimit in [nil, 256] as [Int?] {
            try await withClient([.stream(body, nil)]) { client, ledger in
                var previews: [String] = []
                let reply = try await client.respond(input: Self.input, tools: Self.webTool,
                    maxOutputTokens: requestedLimit, onTextDelta: { previews.append($0) })
                XCTAssertEqual(reply.text, "Hello")
                XCTAssertEqual(previews.last, "Hello")
                XCTAssertEqual(ResponseStreamProtocol.requests.count, 1, "SSE must use the same compatible request")
                let request = try XCTUnwrap(ResponseStreamProtocol.requests.first)
                XCTAssertEqual(request["model"] as? String, OpenAIClient.model)
                XCTAssertEqual((request["tools"] as? [[String: Any]])?.first?["type"] as? String, "web_search")
                XCTAssertEqual((request["reasoning"] as? [String: Any])?["effort"] as? String, nano ? "low" : "none")
                XCTAssertEqual(request["max_output_tokens"] as? Int, requestedLimit ?? (nano ? 1600 : 800))
                XCTAssertEqual(request["max_tool_calls"] as? Int, 1)
                XCTAssertEqual(request["store"] as? Bool, false)
                XCTAssertEqual(request["stream"] as? Bool, true)
                XCTAssertEqual(ResponseStreamProtocol.accepts, ["text/event-stream"])
                XCTAssertEqual(reply.searchCallCount, 0)
                XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost, accuracy: 0.00000001,
                               "A completed stream without search must refund the unused web allowance")
            }
        }
    }

    @MainActor
    func testPlainAndFunctionOnlyRequestsKeepTheCheapestDefaultReasoningAndOutputAllowance() async throws {
        let expectedEffort = OpenAIClient.model.hasPrefix("gpt-5-nano") ? "minimal" : "none"
        let functionTool: [[String: Any]] = [["type": "function", "name": "fixture_inspect", "parameters": [
            "type": "object", "properties": [:], "required": [], "additionalProperties": false]]]
        let body = try wire([added(), delta("Hello"), ["type": "response.completed", "response": answer()]])
        for tools in [[], functionTool] {
            for streaming in [false, true] {
                let steps: [ResponseStreamProtocol.Step] = streaming ? [.stream(body, nil)] : [.json(answer())]
                try await withClient(steps) { client, ledger in
                    let reply: AIReply
                    if streaming {
                        reply = try await client.respond(input: Self.input, tools: tools, onTextDelta: { _ in })
                    } else {
                        reply = try await client.respond(input: Self.input, tools: tools)
                    }
                    XCTAssertEqual(reply.text, "Hello")
                    XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
                    let request = try XCTUnwrap(ResponseStreamProtocol.requests.first)
                    XCTAssertEqual(request["model"] as? String, OpenAIClient.model)
                    XCTAssertEqual((request["tools"] as? [[String: Any]] ?? []).count, tools.count)
                    XCTAssertEqual((request["reasoning"] as? [String: Any])?["effort"] as? String, expectedEffort)
                    XCTAssertEqual(request["max_output_tokens"] as? Int, 800)
                    XCTAssertEqual(request["store"] as? Bool, false)
                    XCTAssertNil(request["max_tool_calls"])
                    XCTAssertNil(request["include"])
                    XCTAssertEqual(reply.searchCallCount, 0)
                    XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost, accuracy: 0.00000001)
                }
            }
        }
    }

    @MainActor
    func testStreamingJSONFallbackUsesTheSameCallAndFlushesFinalText() async throws {
        try await withClient([.json(answer())]) { client, _ in
            var previews: [String] = []
            let reply = try await client.respond(input: Self.input, onTextDelta: { previews.append($0) })
            XCTAssertEqual(reply.text, "Hello")
            XCTAssertEqual(previews.last, "Hello")
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(ResponseStreamProtocol.requests.first?["stream"] as? Bool, true)
            XCTAssertEqual(ResponseStreamProtocol.accepts, ["text/event-stream"])
        }
    }

    @MainActor
    func testCancellationBeforeHTTPHeadersClosesTheStreamAndDoesNotRetry() async throws {
        try await withClient([.holdBeforeHeaders]) { client, ledger in
            let operation = Task { try await client.respond(input: Self.input, onTextDelta: { _ in }) }
            let deadline = Date().addingTimeInterval(1)
            while ResponseStreamProtocol.requests.isEmpty && Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            operation.cancel()
            do { _ = try await operation.value; XCTFail("Cancellation must finish before any HTTP headers") }
            catch { XCTAssertTrue(error is CancellationError || (error as NSError).code == URLError.cancelled.rawValue) }
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(ledger.estimatedSpent, OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: ""), accuracy: 0.00000001)
        }
    }

    @MainActor
    func testTransportCancellationBeforeStartFinishesWithoutOpeningAnyRequest() async throws {
        ResponseStreamProtocol.configure([])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResponseStreamProtocol.self]
        let transport = ResponseHTTPStream(configuration: configuration)
        transport.cancel()
        transport.start(URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!))
        var sawCompletion = false
        for await _ in transport.events {
            if let completion = transport.take().completion {
                XCTAssertThrowsError(try completion.get())
                sawCompletion = true
            }
        }
        XCTAssertTrue(sawCompletion)
        XCTAssertTrue(ResponseStreamProtocol.requests.isEmpty)
        XCTAssertEqual(transport.receivedBytes, 0)
    }

    @MainActor
    func testStreamingPublishesPreviewAndAlwaysFlushesTheVerifiedFinalText() async throws {
        let body = try wire([added(), delta("Hi "), delta("🙂"), ["type": "response.completed", "response": answer("Hi 🙂")]])
        try await withClient([.stream(body, nil)]) { client, ledger in
            var previews: [String] = []
            let reply = try await client.respond(input: Self.input, onTextDelta: { previews.append($0) })
            XCTAssertEqual(reply.text, "Hi 🙂")
            XCTAssertEqual(previews.first, "Hi ")
            XCTAssertEqual(previews.last, "Hi 🙂")
            XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost, accuracy: 0.00000001)
        }
    }

    @MainActor
    func testConnectionLossAfterPartialBytesNeverReplaysGeneration() async throws {
        let body = try wire([added(), delta("Partial")])
        try await withClient([.stream(body, .networkConnectionLost), .json(answer("Must not appear"))]) { client, ledger in
            var previews: [String] = []
            do { _ = try await client.respond(input: Self.input, onTextDelta: { previews.append($0) }); XCTFail("Partial stream must fail") }
            catch { }
            XCTAssertEqual(previews.first, "Partial")
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
            XCTAssertEqual(ledger.estimatedSpent, OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: ""), accuracy: 0.00000001)
        }
    }

    @MainActor
    func testZeroByteConnectionLossCanRetryOnceWithBothChargesReserved() async throws {
        try await withClient([.failure(.networkConnectionLost), .json(answer())]) { client, ledger in
            let reply = try await client.respond(input: Self.input, onTextDelta: { _ in })
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 2)
            let reserve = OpenAIClient.reservationEstimate(input: Self.input, tools: [], instructions: "")
            XCTAssertEqual(ledger.estimatedSpent, reserve + reply.usage.estimatedCost, accuracy: 0.00000001)
        }
    }

    @MainActor
    func testBuiltInSearchIsNeverReplayedEvenBeforeResponseBytes() async throws {
        try await withClient([.failure(.networkConnectionLost), .json(answer())]) { client, _ in
            do { _ = try await client.respond(input: Self.input, tools: Self.webTool, onTextDelta: { _ in }); XCTFail("Built-in tools cannot be replayed") }
            catch { }
            XCTAssertEqual(ResponseStreamProtocol.requests.count, 1)
        }
    }

    @MainActor
    func testWebFeeAndUnusedSearchAllowanceReconcileAgainstActualCalls() async throws {
        for actions in [["search"], ["open_page", "find_in_page"], []] {
            try await withClient([.json(answer(actions: actions))]) { client, ledger in
                let reply = try await client.respond(input: Self.input, tools: Self.webTool)
                let count = actions.filter { $0 == "search" }.count
                XCTAssertEqual(reply.searchCallCount, count)
                XCTAssertEqual(ledger.estimatedSpent, reply.usage.estimatedCost + Double(count) * 0.01, accuracy: 0.00000001)
                let request = try XCTUnwrap(ResponseStreamProtocol.requests.first)
                XCTAssertEqual(request["max_tool_calls"] as? Int, 1)
                XCTAssertEqual(request["include"] as? [String], ["web_search_call.action.sources"])
            }
        }
    }

    @MainActor
    func testSearchBudgetRejectsBeforeAnyNetworkRequest() async throws {
        try await withClient([]) { client, ledger in
            ledger.totalLimit = 0.01
            do { _ = try await client.respond(input: Self.input, tools: Self.webTool); XCTFail("Search needs its fee reserved before sending") }
            catch { guard case OpenAIError.budget = error else { return XCTFail("Expected budget rejection") } }
            XCTAssertTrue(ResponseStreamProtocol.requests.isEmpty)
            XCTAssertEqual(ledger.estimatedSpent, 0)
        }
    }

    @MainActor
    private func withClient(_ steps: [ResponseStreamProtocol.Step],
                            speechSocketFactory: ((URLRequest) -> any SpeechSocket)? = nil,
                            body: @MainActor (OpenAIClient, BudgetLedger) async throws -> Void) async throws {
        ResponseTransportTrace.note("fixture.helper.enter")
        let suite = "ResponseStreamingTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let keys = ["doppiko.lastTransportError", "doppiko.lastResponseMetadata", "doppiko.lastAPIError"]
        var saved: [String: Any] = [:]
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        ResponseStreamProtocol.configure(steps)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResponseStreamProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel(); defaults.removePersistentDomain(forName: suite)
            for key in keys {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "test-key" }, speechTransport: speechSocketFactory == nil ? .speechAPI : .realtime, speechSocketFactory: speechSocketFactory, session: session)
        ResponseTransportTrace.note("fixture.helper.before.body")
        try await body(client, ledger)
    }
}

@MainActor
private final class StreamingSpeechOutputFixture: StreamedSpeechOutput {
    private(set) var isReadyToPlay = false
    private(set) var receivedAudio = false
    var onPlaybackStarted: (() -> Void)?
    var onUtterancePlaybackStarted: ((String) -> Void)?
    private(set) var beginCount = 0
    private(set) var finishCount = 0
    private(set) var chunks: [Data] = []
    private(set) var captions: [String] = []
    var finishError: Error?
    private var started = false
    func begin() throws { beginCount += 1; isReadyToPlay = true; receivedAudio = false; started = false }
    func appendPCM(_ data: Data, utterance: String?) {
        guard isReadyToPlay, !data.isEmpty else { return }
        receivedAudio = true
        chunks.append(data)
        if !started { started = true; onPlaybackStarted?() }
        if let utterance, captions.last != utterance {
            captions.append(utterance)
            onUtterancePlaybackStarted?(utterance)
        }
    }
    func finish() async throws {
        finishCount += 1; isReadyToPlay = false
        if let finishError { throw finishError }
    }
    func simulateRouteGap() { isReadyToPlay = false }
    func stop() { isReadyToPlay = false; receivedAudio = false; onPlaybackStarted = nil; onUtterancePlaybackStarted = nil }
}

private final class ForbiddenStreamingSpeechSocket: SpeechSocket, @unchecked Sendable {
    var isRunning: Bool { false }
    func resume() {}
    func close() {}
    func receive() async throws -> URLSessionWebSocketTask.Message { throw URLError(.cancelled) }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { throw URLError(.cancelled) }
    func ping() async throws { throw URLError(.cancelled) }
}

private final class ResponseStreamProtocol: URLProtocol {
    enum Step { case json([String: Any]), stream(Data, URLError.Code?), failure(URLError.Code), holdBeforeHeaders, holdStream(Data) }
    private static let lock = NSLock()
    private static var steps: [Step] = []
    private static var payloads: [[String: Any]] = []
    private static var headers: [String] = []
    private static var held: ResponseStreamProtocol?
    private var stopped = false
    static var requests: [[String: Any]] { lock.withLock { payloads } }
    static var accepts: [String] { lock.withLock { headers } }
    static func configure(_ values: [Step]) { lock.withLock { steps = values; payloads = []; headers = []; held = nil } }
    static func finishHeld(with data: Data) {
        let instance = lock.withLock { () -> ResponseStreamProtocol? in
            let result = held; held = nil; return result
        }
        guard let instance, !lock.withLock({ instance.stopped }) else { return }
        instance.client?.urlProtocol(instance, didLoad: data)
        instance.client?.urlProtocolDidFinishLoading(instance)
    }
    override class func canInit(with request: URLRequest) -> Bool { ResponseTransportTrace.note("fixture.canInit"); return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.withLock { stopped = true } }
    override func startLoading() {
        ResponseTransportTrace.note("fixture.startLoading.before.body")
        let body = request.httpBody ?? readBody()
        ResponseTransportTrace.note("fixture.startLoading.after.body")
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let step = Self.lock.withLock { () -> Step in
            Self.payloads.append(payload); Self.headers.append(request.value(forHTTPHeaderField: "Accept") ?? "")
            return Self.steps.isEmpty ? .failure(.badServerResponse) : Self.steps.removeFirst()
        }
        switch step {
        case .holdBeforeHeaders: break
        case .failure(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .json(let json): deliver((try? JSONSerialization.data(withJSONObject: json)) ?? Data(), mime: "application/json", failure: nil)
        case .stream(let data, let failure): deliver(data, mime: "text/event-stream", failure: failure)
        case .holdStream(let data):
            Self.lock.withLock { Self.held = self }
            deliver(data, mime: "text/event-stream", failure: nil, finish: false)
        }
    }
    private func deliver(_ data: Data, mime: String, failure: URLError.Code?, finish: Bool = true) {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": mime]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Deliberately split multibyte characters and SSE frame boundaries.
        for offset in stride(from: 0, to: data.count, by: 3) {
            client?.urlProtocol(self, didLoad: Data(data[offset..<min(data.count, offset + 3)]))
        }
        if let failure {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [self] in
                guard !Self.lock.withLock({ stopped }) else { return }
                client?.urlProtocol(self, didFailWithError: URLError(failure))
            }
        } else if finish { client?.urlProtocolDidFinishLoading(self) }
    }
    private func readBody() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
