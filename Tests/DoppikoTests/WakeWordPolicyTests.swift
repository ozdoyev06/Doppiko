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

    func testSlowWakeResultLeavesTheFullResponseIntervalAfterItsCue() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 1, deliveredAt: 3.5, requiresFreshSpeech: false, requiresWords: true)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 5.1, duration: 0.1), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 7.4, duration: 0.1), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 7.6, duration: 0.1), .quietCancel)
    }

    func testCommandPauseWaitsForTheAlreadyPendingLocalWordResult() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 1, deliveredAt: 1.5, requiresFreshSpeech: false, requiresWords: true)
        policy.observeBufferedAudio(dbFS: -18, endingAt: 1.4, duration: 0.4)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 2.6, duration: 0.1,
                                      awaitingCommandWords: true), .none)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 5, duration: 0.1,
                                      awaitingCommandWords: true), .none)
        policy.markCommandWords()
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 5.1, duration: 0.1), .submit)
    }

    func testPendingInferenceCannotAuthorizeSpeechOrWaitForever() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0, deliveredAt: 0, requiresFreshSpeech: false, requiresWords: true)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 4.1, duration: 0.1,
                                      awaitingCommandWords: true), .quietCancel)
        policy.begin(wakeTime: 0, deliveredAt: 0, requiresFreshSpeech: false, requiresWords: true)
        policy.observeBufferedAudio(dbFS: -18, endingAt: 0.4, duration: 0.4)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 13, duration: 0.1,
                                      awaitingCommandWords: true), .quietCancel)
        policy.markCommandWords()
        XCTAssertEqual(policy.observe(dbFS: -18, endingAt: 13.5, duration: 0.4), .none)
    }

    func testCompletedLocalResultWithoutCommandWordsCancelsQuietly() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0, deliveredAt: 0, requiresFreshSpeech: false, requiresWords: true)
        policy.observeBufferedAudio(dbFS: -18, endingAt: 0.4, duration: 0.4)
        XCTAssertEqual(policy.observe(dbFS: -85, endingAt: 1.6, duration: 0.1,
                                      awaitingCommandWords: false), .quietCancel)
    }

    func testContinuousRoomNoiseAfterTheNameCannotKeepRecordingForever() {
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 1, deliveredAt: 2, requiresFreshSpeech: false, requiresWords: true)
        for index in 1..<40 {
            XCTAssertEqual(policy.observe(dbFS: -20, endingAt: 2 + Double(index) / 10,
                                          duration: 0.1), .none)
        }
        XCTAssertTrue(policy.hasCommandSpeech)
        XCTAssertEqual(policy.observe(dbFS: -20, endingAt: 6.1, duration: 0.1), .quietCancel)
        policy.begin(wakeTime: 1, deliveredAt: 2, requiresFreshSpeech: false, requiresWords: true)
        for index in 1..<165 {
            XCTAssertEqual(policy.observe(dbFS: -20, endingAt: 2 + Double(index) / 10,
                                          duration: 0.1, awaitingCommandWords: true), .none)
        }
        XCTAssertEqual(policy.observe(dbFS: -20, endingAt: 18.6, duration: 0.1,
                                      awaitingCommandWords: true), .quietCancel)
    }

    func testOverlappingWakeAudioCannotConfirmPostWakeCommandWords() {
        XCTAssertFalse(WakeWordPolicy.wordsFollowWake(lastWordStart: 9.8, speechEnd: 10.4, wakeEnd: 10),
                       "A word spanning the name boundary can be the wake name itself")
        XCTAssertFalse(WakeWordPolicy.wordsFollowWake(lastWordStart: nil, speechEnd: 11, wakeEnd: 10))
        XCTAssertFalse(WakeWordPolicy.wordsFollowWake(lastWordStart: 10, speechEnd: 10.05, wakeEnd: 10))
        XCTAssertFalse(WakeWordPolicy.wordsFollowWake(lastWordStart: 11, speechEnd: 10.5, wakeEnd: 10))
        XCTAssertFalse(WakeWordPolicy.wordsFollowWake(lastWordStart: .nan, speechEnd: 11, wakeEnd: 10))
        XCTAssertTrue(WakeWordPolicy.wordsFollowWake(lastWordStart: 10.01, speechEnd: 10.5, wakeEnd: 10))
        XCTAssertTrue(WakeWordPolicy.wordsFollowWake(lastWordStart: 12, speechEnd: 12.4, wakeEnd: 10))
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
        XCTAssertFalse(ring.containsAudio(since: 0.25))
        XCTAssertTrue(ring.containsAudio(since: 0.5))
        XCTAssertTrue(ring.pcm(since: 2).isEmpty)
    }

    func testRingKeepsAbsoluteSampleOffsetsAcrossManyUnevenPackets() {
        var ring = WakeAudioRing(duration: 1)
        var original = Data()
        for index in 0..<1_000 {
            let pcm = Data(repeating: UInt8(index % 255), count: (index % 2 == 0 ? 441 : 443) * 2)
            ring.append(.init(pcm: pcm, dbFS: -20))
            original.append(pcm)
        }
        XCTAssertEqual(ring.endSample, Int64(original.count / 2))
        XCTAssertEqual(ring.endTime, Double(original.count / 2) / 24_000)
        let firstSample = ring.endSample - 12_000
        let suffix = ring.pcm(since: Double(firstSample) / 24_000)
        XCTAssertEqual(suffix, Data(original.suffix(24_000)))
        XCTAssertEqual(ring.chunks(since: Double(firstSample) / 24_000).reduce(Data()) { $0 + $1.chunk.pcm }, suffix)
        for offset in [27, 49, 54, 61, 98, 101, 108, 115, 122, 196] {
            let sample = ring.endSample - Int64(offset)
            XCTAssertEqual(ring.pcm(since: Double(sample) / 24_000).count, offset * 2,
                           "Sample-aligned decoder offsets must not lose precision")
        }
    }

    func testMalformedRingInputCannotShiftTheOriginalAudioTimeline() {
        var ring = WakeAudioRing()
        ring.append(.init(pcm: Data([1]), dbFS: -20))
        ring.append(.init(pcm: Data(), dbFS: -20))
        XCTAssertEqual(ring.endSample, 0)
        ring.append(chunk(sample: 1, seconds: 0.5))
        XCTAssertTrue(ring.pcm(since: .nan).isEmpty)
        XCTAssertTrue(ring.chunks(since: .infinity).isEmpty)
        XCTAssertFalse(ring.containsAudio(since: .nan))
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
