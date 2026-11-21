import Foundation
import XCTest
@testable import Doppiko

final class StreamedSpeechRecoveryTests: XCTestCase {
    @MainActor
    func testShortGestureCueStartsAsSoonAsSynthesisEnds() async throws {
        let graph = SpeechPlaybackGraphFixture()
        let player = StreamedSpeechPlayer(makeGraph: { graph })
        try player.begin()
        player.beginGestureBuffering()
        player.appendPCM(samples(0..<1200), utterance: "Here")
        XCTAssertEqual(graph.playCalls, 0)
        player.finishUtterance()
        XCTAssertEqual(player.queuedPlaybackSeconds, 0.05, accuracy: 0.001)
        XCTAssertTrue(player.hasQueuedPlayback)
        XCTAssertEqual(graph.playCalls, 1)
        graph.completeAll()
        XCTAssertFalse(player.hasQueuedPlayback)
        try await player.finish()
    }

    @MainActor
    func testUsableConfigurationNotificationKeepsQueueAndDoesNotRestartOrRepeatSpeech() async throws {
        let graph = SpeechPlaybackGraphFixture()
        var constructions = 0, starts = 0
        let player = StreamedSpeechPlayer(makeGraph: { constructions += 1; return graph })
        try player.begin()
        player.onPlaybackStarted = { starts += 1 }
        let pcm = samples(0..<2400)
        player.appendPCM(pcm, utterance: "One accepted answer")
        graph.onConfigurationChange?()
        XCTAssertTrue(player.isReadyToPlay)
        XCTAssertEqual(constructions, 1)
        XCTAssertEqual(graph.scheduled.reduce(into: Data(), { $0.append($1) }), pcm)
        graph.completeAll()
        try await player.finish()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(graph.playCalls, 1)
        XCTAssertTrue(player.receivedAudio)
    }

    @MainActor
    func testStoppedGraphResumesOnlyUnplayedPCMAndRejectsOldBufferCallbacks() async throws {
        let first = SpeechPlaybackGraphFixture(), second = SpeechPlaybackGraphFixture()
        var constructions = 0, starts = 0
        let player = StreamedSpeechPlayer(makeGraph: {
            constructions += 1; return constructions == 1 ? first : second
        }, recoverySleep: { _ in await Task.yield() })
        try player.begin()
        player.onPlaybackStarted = { starts += 1 }
        player.appendPCM(samples(0..<2400), utterance: "Keep the same voice")
        first.renderedSourceFrames = 960
        first.isRunning = false
        first.onConfigurationChange?()
        player.appendPCM(samples(2400..<2880))
        await waitUntil { second.scheduled.count == 4 }
        XCTAssertEqual(second.scheduled.reduce(into: Data(), { $0.append($1) }), samples(960..<2880))
        XCTAssertEqual(first.stopCalls, 1)
        XCTAssertTrue(player.isReadyToPlay)
        XCTAssertEqual(starts, 1, "An output rebuild must not repeat the utterance's start callback")

        // AVAudioPlayerNode can call completion while stop() flushes buffers.
        // That old callback cannot acknowledge audio queued on the new graph.
        first.completeAll()
        let finishing = Task { @MainActor in try await player.finish() }
        await Task.yield()
        XCTAssertTrue(player.isStarted)
        second.completeAll()
        try await finishing.value
        XCTAssertTrue(player.receivedAudio)
        XCTAssertEqual(constructions, 2)
    }

    @MainActor
    func testMissingRenderTimelineNeverReplaysTheUncertainActiveFragment() async throws {
        let first = SpeechPlaybackGraphFixture(), second = SpeechPlaybackGraphFixture()
        var constructions = 0
        var clock: TimeInterval = 0
        let player = StreamedSpeechPlayer(makeGraph: {
            constructions += 1; return constructions == 1 ? first : second
        }, recoverySleep: { _ in await Task.yield() }, now: { clock })
        try player.begin()
        player.appendPCM(samples(0..<2400))
        player.appendPCM(samples(2400..<2880))
        first.renderedSourceFrames = nil
        first.isRunning = false
        clock = 0.015625 // 375 possible source frames, exactly representable.
        first.onConfigurationChange?()
        await waitUntil { !second.scheduled.isEmpty }
        XCTAssertEqual(second.scheduled.reduce(into: Data(), { $0.append($1) }), samples(375..<2880),
                       "The possibly heard prefix must not be replayed when the render timeline is lost")
        second.completeAll()
        try await player.finish()
        XCTAssertEqual(constructions, 2)
    }

    @MainActor
    func testUnknownRenderPositionAccountsForNetworkGapsInsteadOfSkippingNewlyReceivedAudio() async throws {
        let first = SpeechPlaybackGraphFixture(), second = SpeechPlaybackGraphFixture()
        var constructions = 0
        var clock: TimeInterval = 0
        let player = StreamedSpeechPlayer(makeGraph: {
            constructions += 1; return constructions == 1 ? first : second
        }, recoverySleep: { _ in await Task.yield() }, now: { clock })
        try player.begin()
        player.appendPCM(samples(0..<2400))
        first.completeAll()
        clock = 10
        player.appendPCM(samples(2400..<2880))
        clock += 0.0078125 // 187.5 frames could have played after this chunk arrived.
        first.renderedSourceFrames = nil
        first.isRunning = false
        first.onConfigurationChange?()
        await waitUntil { !second.scheduled.isEmpty }
        XCTAssertEqual(second.scheduled.reduce(into: Data(), { $0.append($1) }), samples(2588..<2880))
        second.completeAll()
        try await player.finish()
    }

    @MainActor
    func testMissingDeviceRetriesLocallyThenReportsFailureWithoutInventingPlayback() async throws {
        let first = SpeechPlaybackGraphFixture()
        var constructions = 0
        let player = StreamedSpeechPlayer(makeGraph: {
            constructions += 1
            if constructions == 1 { return first }
            throw StreamedSpeechError.format
        }, recoverySleep: { _ in await Task.yield() })
        try player.begin()
        player.appendPCM(samples(0..<2400))
        first.isRunning = false
        first.renderedSourceFrames = 0
        first.onConfigurationChange?()
        await waitUntil { !player.isStarted }
        XCTAssertEqual(constructions, 6, "Only five local graph rebuilds are allowed for this utterance")
        XCTAssertTrue(player.receivedAudio)
        XCTAssertFalse(player.isReadyToPlay)
        do { try await player.finish(); XCTFail("A disconnected output must not be accepted as played") }
        catch StreamedSpeechError.outputStopped { }
    }

    @MainActor
    func testStopCancelsRouteRetryAndLateNotificationCannotInterruptTheNextAnswer() async throws {
        let first = SpeechPlaybackGraphFixture(), second = SpeechPlaybackGraphFixture()
        var constructions = 0
        let player = StreamedSpeechPlayer(makeGraph: {
            constructions += 1; return constructions == 1 ? first : second
        }, recoverySleep: { _ in try await Task.sleep(nanoseconds: 100_000_000) })
        try player.begin()
        player.appendPCM(samples(0..<2400))
        let staleNotification = first.onConfigurationChange
        first.isRunning = false
        first.renderedSourceFrames = 480
        staleNotification?()
        await Task.yield()
        player.stop()
        try player.begin()
        player.appendPCM(samples(4000..<6400))
        staleNotification?()
        first.completeAll()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(constructions, 2, "Cancelled route retries must never create a graph for a newer answer")
        XCTAssertTrue(player.isReadyToPlay)
        XCTAssertEqual(second.scheduled.reduce(into: Data(), { $0.append($1) }), samples(4000..<6400))
        second.completeAll()
        try await player.finish()
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if predicate() { return }
            await Task.yield()
        }
        XCTAssertTrue(predicate(), "Local graph recovery did not settle", file: file, line: line)
    }
    private func samples(_ range: Range<Int>) -> Data {
        var bytes = Data()
        for sample in range {
            let value = UInt16(sample)
            bytes.append(UInt8(truncatingIfNeeded: value))
            bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        return bytes
    }
}

@MainActor
private final class SpeechPlaybackGraphFixture: SpeechPlaybackGraph {
    var isRunning = false
    var outputFormat = SpeechOutputFormat(sampleRate: 48_000, channels: 2)
    var renderedSourceFrames: Int64? = 0
    var onConfigurationChange: (() -> Void)?
    var scheduled: [Data] = []
    var callbacks: [@MainActor () -> Void] = []
    var playCalls = 0, stopCalls = 0
    func start() throws { isRunning = true }
    func schedule(_ pcm: Data, completion: @escaping @MainActor () -> Void) throws {
        scheduled.append(pcm); callbacks.append(completion)
    }
    func play() { playCalls += 1 }
    func stop() { stopCalls += 1; isRunning = false; onConfigurationChange = nil }
    func completeAll() {
        let callbacks = callbacks
        self.callbacks = []
        for callback in callbacks { callback() }
    }
}
