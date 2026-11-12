import Foundation
import XCTest
@testable import Doppiko

final class WakeWordPolicyTests: XCTestCase {
    @MainActor
    func testFinishingAnInactiveListenerNeverOpensAudioOrEmitsACommand() {
        let listener = WakeWordListener()
        var commands = 0, silence = 0, recordingChanges = 0
        listener.onCommand = { _ in commands += 1 }
        listener.onSilence = { silence += 1 }
        listener.onRecording = { _ in recordingChanges += 1 }
        listener.finishCommandNow()
        XCTAssertEqual(listener.state, .stopped)
        XCTAssertNil(listener.backend)
        XCTAssertEqual(commands, 0)
        XCTAssertEqual(silence, 0)
        XCTAssertEqual(recordingChanges, 0)
    }

    func testWakeNameMatchingAcceptsOnlyTheTwoNamesAsWholeCommands() {
        for name in ["Doppiko", "doppiko", " Доппико! ", "ДОППИКО", "Doppiko,"] {
            XCTAssertTrue(WakeWordPolicy.isWakeName(name), name)
        }
        for other in ["Допико", "Hey Doppiko", "Doppikology", "Doppiko open Safari", "Clicky", "", "доппикон"] {
            XCTAssertFalse(WakeWordPolicy.isWakeName(other), other)
        }
    }

    func testSilenceAfterWakeCancelsQuietlyWithoutSubmittingAnything() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 1, deliveredAt: 1, requiresFreshSpeech: true, requiresWords: false)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 4.9, duration: 0.1), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 5.3, duration: 0.1), .quietCancel)
        XCTAssertEqual(policy.observe(dbFS: -15, endingAt: 6, duration: 0.4), .none,
                       "A cancelled generation cannot submit late speech")
    }

    func testLegacyWakeTailDoesNotCountAsACommand() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 10, deliveredAt: 10, requiresFreshSpeech: true, requiresWords: false)
        XCTAssertEqual(policy.observe(dbFS: -18, endingAt: 10.1, duration: 0.1), .none)
        XCTAssertFalse(policy.hasCommandSpeech)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 14.3, duration: 0.1), .quietCancel)
    }

    func testCommandRequiresSustainedVoiceThenARealPause() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0, deliveredAt: 0, requiresFreshSpeech: true, requiresWords: false)
        XCTAssertEqual(policy.observe(dbFS: -20, endingAt: 0.5, duration: 0.25), .none)
        XCTAssertTrue(policy.hasCommandSpeech)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 1.4, duration: 0.1), .none)
        XCTAssertEqual(policy.observe(dbFS: -20, endingAt: 1.5, duration: 0.1), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 2.5, duration: 0.1), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 2.7, duration: 0.1), .submit)
    }

    func testOnDevicePathRequiresActualRecognizedWordsAfterWake() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0, deliveredAt: 0, requiresFreshSpeech: false, requiresWords: true)
        XCTAssertEqual(policy.observe(dbFS: -15, endingAt: 0.3, duration: 0.3), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 1.5, duration: 0.1), .quietCancel)
        policy.begin(wakeTime: 2, deliveredAt: 2, requiresFreshSpeech: false, requiresWords: true)
        policy.markCommandWords()
        XCTAssertEqual(policy.observe(dbFS: -15, endingAt: 2.3, duration: 0.3), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 3.5, duration: 0.1), .submit)
    }

    func testBriefClicksAndNonfiniteMeterValuesCannotSendACommand() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0, deliveredAt: 0, requiresFreshSpeech: true, requiresWords: false)
        XCTAssertEqual(policy.observe(dbFS: -5, endingAt: 0.4, duration: 0.02), .none)
        XCTAssertEqual(policy.observe(dbFS: .nan, endingAt: 1, duration: 0.5), .none)
        XCTAssertEqual(policy.observe(dbFS: -15, endingAt: .infinity, duration: 0.5), .none)
        XCTAssertFalse(policy.hasCommandSpeech)
        XCTAssertEqual(policy.observe(dbFS: -90, endingAt: 4.3, duration: 0.1), .quietCancel)
    }

    func testExistingEightMBUploadBoundaryIncludesTheWAVHeader() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0, deliveredAt: 0, requiresFreshSpeech: false, requiresWords: false)
        XCTAssertEqual(policy.observe(dbFS: -15, endingAt: 0.5, duration: 0.5,
                                      pcmBytes: WakeWordPolicy.maximumPCMBytes), .none)
        XCTAssertEqual(policy.observe(dbFS: -15, endingAt: 0.6, duration: 0.1,
                                      pcmBytes: WakeWordPolicy.maximumPCMBytes + 2), .inputLimit)
        XCTAssertEqual(WakeWordPolicy.maximumPCMBytes + 44, 8_000_000)
    }

    func testRingPreservesLeadingCommandSamplesButBoundsOldAudio() {
        var ring = WakeAudioRing(duration: 1)
        let first = chunk(sample: 1, seconds: 0.5)
        let second = chunk(sample: 2, seconds: 0.5)
        let third = chunk(sample: 3, seconds: 0.5)
        ring.append(first); ring.append(second); ring.append(third)
        XCTAssertEqual(ring.endTime, 1.5, accuracy: 0.0001)
        XCTAssertEqual(ring.pcm(since: 0), second.pcm + third.pcm)
        XCTAssertEqual(ring.pcm(since: 0.75), Data(second.pcm.dropFirst(12_000)) + third.pcm)
        XCTAssertEqual(ring.chunks(since: 0.75).map(\.endingAt), [1, 1.5])
        XCTAssertTrue(ring.pcm(since: 2).isEmpty)
    }

    func testBufferedVADCanRecoverCommandSpeechBeforeTheWakeCallback() {
        var ring = WakeAudioRing()
        ring.append(chunk(sample: 1, seconds: 0.4))
        ring.append(.init(pcm: chunk(sample: 0, seconds: 0.2).pcm, dbFS: -85))
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0, deliveredAt: ring.endTime, requiresFreshSpeech: false, requiresWords: true)
        for entry in ring.chunks(since: 0) {
            policy.observeBufferedAudio(dbFS: entry.chunk.dbFS, endingAt: entry.endingAt, duration: entry.chunk.duration)
        }
        policy.markCommandWords()
        XCTAssertTrue(policy.hasCommandSpeech)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 1.6, duration: 0.1), .submit)
    }

    func testWAVContainsMono24k16BitPCMWithoutTemporaryFiles() {
        let pcm = Data([0, 0, 1, 0, 255, 127, 0, 128])
        let wav = WakeWordPolicy.wav(pcm: pcm)
        XCTAssertEqual(wav.count, pcm.count + 44)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .utf8), "RIFF")
        XCTAssertEqual(String(data: wav[8..<16], encoding: .utf8), "WAVEfmt ")
        XCTAssertEqual(Array(wav[22..<24]), [1, 0])
        XCTAssertEqual(Array(wav[24..<28]), [192, 93, 0, 0])
        XCTAssertEqual(Array(wav[34..<36]), [16, 0])
        XCTAssertEqual(Data(wav.dropFirst(44)), pcm)
    }

    private func chunk(sample: UInt8, seconds: Double) -> WakeAudioChunk {
        .init(pcm: Data(repeating: sample, count: Int(seconds * 48_000)), dbFS: -20)
    }
}
