import Foundation
import XCTest
@testable import Doppiko

final class SpeechStreamCoordinatorTests: XCTestCase {
    @MainActor
    func testTransportRestartAndFinalDoNotRepeatEarlierSentencesInAnotherOrder() async {
        var heard = SpokenHistory()
        _ = heard.takeNew("Вот первая башня. Справа мост.")
        _ = heard.takeNew("橋が見えます。")
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "cedar", history: heard,
            synthesize: synth.generate, onPCM: { _, _ in })
        coordinator.narrate(.init(requestID: UUID(), itemID: "again", phase: .commentary,
            text: "**СПРАВА МОСТ!**", isItemComplete: true), completeCue: true)
        await coordinator.finalize("Справа мост! Высота — 90 м. Вот первая башня. 橋が見えます。")
        XCTAssertEqual(synth.calls.map(\.text), ["Высота — 90 м."])
        XCTAssertEqual(heard.remaining("橋が見えます。ここに川があります。"), "ここに川があります。")
        _ = heard.takeNew("Цена выросла на 3.5 процента.")
        XCTAssertEqual(heard.remaining("Цена не выросла на 3.5 процента."), "Цена не выросла на 3.5 процента.")
    }

    private func update(_ text: String, phase: AISpeechTextUpdate.Phase = .unphased,
                        request: UUID, item: String = "message") -> AISpeechTextUpdate {
        .init(requestID: request, itemID: item, phase: phase, text: text, isItemComplete: false)
    }

    @MainActor
    func testUpcomingPointBuffersSilentlyThenStreamsRemainingAudioOnce() async throws {
        let (events, gate) = AsyncStream<Void>.makeStream()
        var firstChunkReady = false
        var heard = Data()
        var renders = 0
        let cue = PreparedPointSpeech { emit in
            renders += 1
            emit(Data([1, 2]))
            firstChunkReady = true
            for await _ in events { break }
            emit(Data([3, 4]))
            return Data([1, 2, 3, 4])
        }
        while !firstChunkReady { await Task.yield() }
        XCTAssertTrue(heard.isEmpty)
        let playback = Task { @MainActor in try await cue.play { heard.append($0) } }
        while heard.isEmpty { await Task.yield() }
        XCTAssertEqual(heard, Data([1, 2]))
        gate.yield(()); gate.finish()
        let complete = try await playback.value
        XCTAssertEqual(complete, heard)
        XCTAssertEqual(heard, Data([1, 2, 3, 4]))
        XCTAssertEqual(renders, 1)
    }

    @MainActor
    func testCompletedDesktopExplanationAndFinalShareTheSelectedVoice() async {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "cedar",
            synthesize: synth.generate, onPCM: { _, _ in })
        let request = UUID()
        coordinator.narrate(update("Follow", phase: .commentary, request: request))
        let step = AISpeechTextUpdate(requestID: request, itemID: "step", phase: .commentary,
                                      text: "Follow the curve.", isItemComplete: true)
        coordinator.narrate(step)
        coordinator.narrate(step)
        await coordinator.finalize("Follow the curve. The curve is symmetric.")
        XCTAssertEqual(synth.calls.map(\.text), ["Follow the curve.", "The curve is symmetric."])
        XCTAssertEqual(synth.calls.map(\.voice), ["cedar", "cedar"])
    }

    @MainActor
    func testCompletePreviewWaitsAndTheWholeFinalUsesOneSelectedVoice() async {
        let synth = SpeechSynthesisFixture()
        var captions: [String] = []
        var pcm = Data()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "cedar", synthesize: synth.generate,
            onPCM: { data, _ in pcm.append(data) }, onUtteranceReady: { captions.append($0) })
        let request = UUID()
        coordinator.receive(update("The answer is forty-two. More", request: request))
        await Task.yield()
        XCTAssertTrue(synth.calls.isEmpty)
        XCTAssertTrue(captions.isEmpty)
        XCTAssertTrue(pcm.isEmpty)
        let final = "The answer is forty-two. More detail is available here."
        await coordinator.finalize(final)
        XCTAssertEqual(synth.calls.map(\.text), [final])
        XCTAssertEqual(synth.calls.map(\.voice), ["cedar"])
        XCTAssertEqual(captions, [final])
        XCTAssertEqual(pcm, Data([0, 0]))
        XCTAssertEqual(coordinator.utteranceCount, 1)
        XCTAssertEqual(coordinator.spokenText, final)
    }

    @MainActor
    func testToolProgressAcrossRoundsNeverConsumesASeparateUtteranceOrCharacterBudget() async {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate, onPCM: { _, _ in })
        for _ in 0..<20 {
            coordinator.receive(update("I will inspect the selected window.", phase: .commentary, request: UUID()))
        }
        await Task.yield()
        XCTAssertTrue(synth.calls.isEmpty)
        XCTAssertEqual(coordinator.utteranceCount, 0)
        await coordinator.finalize(String(repeating: "The corrected value is available. 👋 ", count: 30))
        XCTAssertEqual(synth.calls.count, 1)
        XCTAssertTrue(synth.calls[0].text.hasPrefix("The corrected value"))
        XCTAssertLessThanOrEqual(synth.calls[0].text.count, 320)
        XCTAssertEqual(coordinator.spokenCharacterCount, synth.calls[0].text.count)
    }

    @MainActor
    func testLongFinalUsesOneConciseUtteranceWithMatchingCaptionAndPinnedVoice() async {
        let synth = SpeechSynthesisFixture()
        var captions: [String] = []
        var pcmLabels: [String] = []
        var selectedVoice = "cedar"
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: selectedVoice, synthesize: synth.generate,
            onPCM: { _, text in pcmLabels.append(text) }, onUtteranceReady: { captions.append($0) })
        coordinator.receive(update("Сейчас подготовлю подробный ответ.", request: UUID()))
        await Task.yield()
        XCTAssertTrue(synth.calls.isEmpty)
        XCTAssertTrue(captions.isEmpty)
        selectedVoice = "marin"
        let expected = "Проверка завершена. Значение — 3.14 м."
        await coordinator.finalize(expected + " " + String(repeating: "Подробности доступны в чате. ", count: 20))
        await coordinator.finalize("Повторный final не должен озвучиваться.")
        XCTAssertEqual(synth.calls.map(\.text), [expected])
        XCTAssertEqual(synth.calls.map(\.voice), ["cedar"])
        XCTAssertEqual(selectedVoice, "marin")
        XCTAssertEqual(captions, [expected])
        XCTAssertEqual(pcmLabels, [expected])
        XCTAssertEqual(coordinator.spokenText, expected)
        XCTAssertEqual(coordinator.utteranceCount, 1)
    }

    @MainActor
    func testOneSynthesisStreamsPCMBeforeItCompletesAndConcurrentFinalizeDoesNotReplay() async throws {
        let synth = SpeechSynthesisFixture()
        synth.holdsAfterPCM = true
        var pcm = Data()
        var finished = false
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "cedar", synthesize: synth.generate,
                                                  onPCM: { data, _ in pcm.append(data) })
        let first = Task { @MainActor in
            await coordinator.finalize("One stable voice renders the accepted answer.")
            finished = true
        }
        defer { synth.release(); first.cancel() }
        try await waitUntil { !pcm.isEmpty }
        XCTAssertFalse(finished, "PCM must stream while the same synthesis is still active")
        let repeated = Task { @MainActor in await coordinator.finalize("This later call must not replace or repeat it.") }
        await Task.yield()
        XCTAssertEqual(synth.calls.count, 1)
        synth.release()
        await first.value
        await repeated.value
        await coordinator.finalize("A third final must also stay silent.")
        XCTAssertEqual(synth.calls.map(\.text), ["One stable voice renders the accepted answer."])
        XCTAssertEqual(synth.calls.map(\.voice), ["cedar"])
        XCTAssertEqual(pcm, Data([0, 0, 1, 0]))
        XCTAssertEqual(coordinator.utteranceCount, 1)
    }

    @MainActor
    func testIncompletePreviewAndUnsupportedVoiceUseOneNormalizedFinalUtterance() async {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "invalid", synthesize: synth.generate, onPCM: { _, _ in })
        coordinator.receive(update("The answer is still arriving", request: UUID()))
        await Task.yield()
        XCTAssertTrue(synth.calls.isEmpty)
        await coordinator.finalize("The answer is still arriving without a full stop")
        XCTAssertEqual(synth.calls.count, 1)
        XCTAssertEqual(synth.calls.first?.voice, "marin")
    }

    @MainActor
    func testCancellationBeforeFinalStartsNoSynthesis() async {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate, onPCM: { _, _ in })
        coordinator.receive(update("A complete preview must still stay silent.", request: UUID()))
        coordinator.cancel()
        await coordinator.finalize("This answer must stay silent.")
        XCTAssertTrue(synth.calls.isEmpty)
        XCTAssertEqual(coordinator.utteranceCount, 0)
    }

    @MainActor
    func testCancellationSuppressesLatePCMAndNeverRegeneratesTheFinal() async throws {
        let synth = SpeechSynthesisFixture()
        synth.holds = true
        var delivered = Data()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate,
                                                  onPCM: { bytes, _ in delivered.append(bytes) })
        let final = Task { @MainActor in await coordinator.finalize("One accepted final answer.") }
        defer { synth.release(); final.cancel() }
        try await waitUntil { synth.calls.count == 1 }
        coordinator.cancel()
        synth.deliverLatePCM()
        synth.release()
        await final.value
        await coordinator.finalize("No second voice should start.")
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertEqual(synth.calls.count, 1)
        XCTAssertTrue(coordinator.isCancelled)
    }

    @MainActor
    func testRewrittenPreviewsAreSilentAndOnlyTheAuthoritativeFinalIsSynthesized() async {
        let synth = SpeechSynthesisFixture()
        var delivered: [String] = []
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate,
                                                  onPCM: { _, text in delivered.append(text) })
        let request = UUID()
        coordinator.receive(update("The selected label is December.", request: request))
        await Task.yield()
        coordinator.receive(update("The selected label is November.", request: request))
        coordinator.receive(update("A stale request has another public sentence.", request: UUID()))
        XCTAssertTrue(synth.calls.isEmpty)
        await coordinator.finalize("The selected label is November.")
        XCTAssertEqual(synth.calls.map(\.text), ["The selected label is November."])
        XCTAssertEqual(delivered, ["The selected label is November."])
    }

    @MainActor
    func testPartialAudioFailureIsNeverRegeneratedAndFinalTextRemainsAvailable() async {
        let synth = SpeechSynthesisFixture()
        synth.failAfterPCM = true
        var failures = 0
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate,
            onPCM: { _, _ in }, onFailure: { _ in failures += 1 })
        await coordinator.finalize("The answer is forty-two. A longer explanation follows.")
        XCTAssertTrue(coordinator.hasFailed)
        await coordinator.finalize("The answer is forty-two. A longer explanation follows.")
        XCTAssertEqual(synth.calls.count, 1)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(coordinator.spokenText, "The answer is forty-two. A longer explanation follows.")
    }

    @MainActor
    func testMarkupIsNormalizedOnceForTheWholeFinalAnswer() async {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate, onPCM: { _, _ in })
        coordinator.receive(update("**The answer is forty-two.** [1]", request: UUID()))
        await coordinator.finalize("**The answer is forty-two.** [1] Read [the explanation](https://example.com).")
        XCTAssertEqual(synth.calls.map(\.text), ["The answer is forty-two. Read the explanation."])
        XCTAssertEqual(SpeechStreamCoordinator.speechText("# Result\n```swift\nsecret()\n```\nDone. https://example.com 【1†source】"), "Result Done.")
    }

    @MainActor
    func testSelectedVoiceIsImmutableForTheAnswerAndAChangedChoiceAppliesToTheNextAnswer() async {
        let synth = SpeechSynthesisFixture()
        var selected = "cedar"
        let current = SpeechStreamCoordinator(operationID: UUID(), voice: selected, synthesize: synth.generate, onPCM: { _, _ in })
        selected = "marin"
        current.receive(update("The preview does not start another speaker.", request: UUID()))
        await current.finalize("Первый ответ остаётся голосом Cedar.")
        let next = SpeechStreamCoordinator(operationID: UUID(), voice: selected, synthesize: synth.generate, onPCM: { _, _ in })
        await next.finalize("Следующий ответ использует выбранный Marin.")
        XCTAssertEqual(synth.calls.map(\.voice), ["cedar", "marin"])
    }

    func testCaptionFrameScheduleWaitsForTheSecondSegmentAndBoundsRepeatedLabels() {
        var schedule = SpeechCaptionSchedule()
        schedule.enqueue("First sentence", atFrame: 0)
        schedule.enqueue("First sentence", atFrame: 960)
        schedule.enqueue("Second sentence", atFrame: 48_000)
        XCTAssertEqual(schedule.takeReady(throughFrame: 0), ["First sentence"])
        XCTAssertEqual(schedule.takeReady(throughFrame: 47_999), [])
        XCTAssertEqual(schedule.takeReady(throughFrame: 48_000), ["Second sentence"])
        XCTAssertTrue(schedule.isEmpty)
        schedule.enqueue("No third paid chunk", atFrame: 50_000)
        XCTAssertTrue(schedule.isEmpty)
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(1)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
}

@MainActor
private final class SpeechSynthesisFixture {
    struct Call { let text: String; let voice: String }
    var calls: [Call] = []
    var holds = false
    var holdsAfterPCM = false
    var failAfterPCM = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var lastPCM: (@MainActor (Data) -> Void)?
    func generate(_ text: String, _ voice: String, _ onPCM: @escaping @MainActor (Data) -> Void) async throws -> Data {
        calls.append(.init(text: text, voice: voice))
        lastPCM = onPCM
        if holds { await withCheckedContinuation { continuation = $0 } }
        try Task.checkCancellation()
        onPCM(Data([0, 0]))
        if failAfterPCM { throw URLError(.networkConnectionLost) }
        if holdsAfterPCM {
            await withCheckedContinuation { continuation = $0 }
            try Task.checkCancellation()
            onPCM(Data([1, 0]))
            return Data([0, 0, 1, 0])
        }
        return Data([0, 0])
    }
    func deliverLatePCM() { lastPCM?(Data([1, 0])) }
    func release() { let pending = continuation; continuation = nil; pending?.resume() }
}
