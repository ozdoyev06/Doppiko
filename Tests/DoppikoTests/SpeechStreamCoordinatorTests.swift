import Foundation
import XCTest
@testable import Doppiko

final class SpeechStreamCoordinatorTests: XCTestCase {
    private func update(_ text: String, phase: AISpeechTextUpdate.Phase = .unphased,
                        request: UUID, item: String = "message") -> AISpeechTextUpdate {
        .init(requestID: request, itemID: item, phase: phase, text: text, isItemComplete: false)
    }

    @MainActor
    func testFirstSentenceStartsBeforeFinalAndFinalDoesNotRepeatItsPrefix() async throws {
        let synth = SpeechSynthesisFixture()
        var captions: [String] = []
        var pcm = Data()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "cedar", synthesize: synth.generate,
            onPCM: { data, _ in pcm.append(data) }, onUtteranceReady: { captions.append($0) })
        let request = UUID()
        coordinator.receive(update("The answer is forty-two. More", request: request))
        try await waitUntil { synth.calls.count == 1 }
        XCTAssertEqual(synth.calls.map(\.text), ["The answer is forty-two."])
        XCTAssertEqual(synth.calls.map(\.voice), ["cedar"])
        XCTAssertEqual(captions, ["The answer is forty-two."])
        await coordinator.finalize("The answer is forty-two. More detail is available here.")
        XCTAssertEqual(synth.calls.map(\.text), ["The answer is forty-two.", "More detail is available here."])
        XCTAssertEqual(synth.calls.map(\.voice), ["cedar", "cedar"])
        XCTAssertEqual(pcm, Data([0, 0, 0, 0]))
        XCTAssertEqual(coordinator.utteranceCount, 2)
        XCTAssertEqual(coordinator.spokenText, "The answer is forty-two. More detail is available here.")
    }

    @MainActor
    func testToolRoundsShareOnlyOneProgressSlotAndAnAggregateCharacterLimit() async throws {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate, onPCM: { _, _ in })
        coordinator.receive(update("I will inspect the selected window.", phase: .commentary, request: UUID()))
        try await waitUntil { synth.calls.count == 1 }
        for _ in 0..<8 { coordinator.receive(update("I will inspect another public item.", phase: .commentary, request: UUID())) }
        await coordinator.finalize(String(repeating: "The corrected value is available. ", count: 30))
        XCTAssertEqual(synth.calls.count, 2)
        XCTAssertEqual(synth.calls.first?.text, "I will inspect the selected window.")
        XCTAssertTrue(synth.calls.last?.text.hasPrefix("The corrected value") == true)
        XCTAssertLessThanOrEqual(synth.calls.reduce(0) { $0 + $1.text.count }, 320)
        XCTAssertLessThanOrEqual(coordinator.spokenCharacterCount, 320)
    }

    @MainActor
    func testFinalArrivingBeforeAnySynthesisCoalescesIntoOnePaidUtterance() async {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate, onPCM: { _, _ in })
        coordinator.receive(update("The answer is forty-two.", request: UUID()))
        await coordinator.finalize("The answer is forty-two. More detail is available here.")
        XCTAssertEqual(synth.calls.map(\.text), ["The answer is forty-two. More detail is available here."])
        XCTAssertEqual(coordinator.utteranceCount, 1)
    }

    @MainActor
    func testIncompleteSentenceWaitsAndOneFinalAnswerUsesOnlyOneUtterance() async {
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
    func testCancellationSuppressesLatePCMAndNeverStartsTheFinalUtterance() async throws {
        let synth = SpeechSynthesisFixture()
        synth.holds = true
        defer { synth.release() }
        var delivered = Data()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate,
                                                  onPCM: { bytes, _ in delivered.append(bytes) })
        coordinator.receive(update("I will inspect the selected window.", request: UUID()))
        try await waitUntil { synth.calls.count == 1 }
        coordinator.cancel()
        synth.deliverLatePCM()
        synth.release()
        await coordinator.finalize("This answer must stay silent.")
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertEqual(synth.calls.count, 1)
        XCTAssertTrue(coordinator.isCancelled)
    }

    @MainActor
    func testRewrittenPublicPrefixStopsOldPCMAndPreservesAuthoritativeFinal() async throws {
        let synth = SpeechSynthesisFixture()
        synth.holds = true
        defer { synth.release() }
        var delivered: [String] = []
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate,
                                                  onPCM: { _, text in delivered.append(text) })
        let request = UUID()
        coordinator.receive(update("The selected label is December.", request: request))
        try await waitUntil { synth.calls.count == 1 }
        coordinator.receive(update("The selected label is November.", request: request))
        synth.deliverLatePCM()
        XCTAssertTrue(delivered.isEmpty)
        synth.holds = false
        synth.release()
        await coordinator.finalize("The selected label is November.")
        XCTAssertEqual(synth.calls.count, 2)
        XCTAssertEqual(synth.calls.last?.text, "The selected label is November.")
        XCTAssertEqual(delivered, ["The selected label is November."])
    }

    @MainActor
    func testPartialAudioFailureIsNeverRegeneratedAndFinalTextRemainsAvailable() async throws {
        let synth = SpeechSynthesisFixture()
        synth.failAfterPCM = true
        var failures = 0
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate,
            onPCM: { _, _ in }, onFailure: { _ in failures += 1 })
        coordinator.receive(update("The answer is forty-two.", request: UUID()))
        try await waitUntil { coordinator.hasFailed }
        await coordinator.finalize("The answer is forty-two. A longer explanation follows.")
        XCTAssertEqual(synth.calls.count, 1)
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(coordinator.hasFailed)
    }

    @MainActor
    func testMarkupNormalizationIsIdenticalForStreamingAndFinalPrefixRemoval() async throws {
        let synth = SpeechSynthesisFixture()
        let coordinator = SpeechStreamCoordinator(operationID: UUID(), voice: "marin", synthesize: synth.generate, onPCM: { _, _ in })
        coordinator.receive(update("**The answer is forty-two.** [1]", request: UUID()))
        try await waitUntil { synth.calls.count == 1 }
        await coordinator.finalize("**The answer is forty-two.** [1] Read [the explanation](https://example.com).")
        XCTAssertEqual(synth.calls.map(\.text), ["The answer is forty-two.", "Read the explanation."])
        XCTAssertEqual(SpeechStreamCoordinator.speechText("# Result\n```swift\nsecret()\n```\nDone. https://example.com 【1†source】"), "Result Done.")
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
        return Data([0, 0])
    }
    func deliverLatePCM() { lastPCM?(Data([1, 0])) }
    func release() { let pending = continuation; continuation = nil; pending?.resume() }
}
