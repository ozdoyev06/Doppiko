import Foundation
import XCTest
@testable import Doppiko

final class LocalKeywordDetectorTests: XCTestCase {
    private func chunk(_ seconds: Double, dbFS: Double) -> WakeAudioChunk {
        .init(pcm: Data(repeating: 0, count: Int(seconds * 24_000) * 2), dbFS: dbFS)
    }

    func testShortReadyLineIsReadWhileWorkerKeepsItsPipeOpen() throws {
        let pipe = Pipe()
        let reader = try LocalKeywordPipeReader(handle: pipe.fileHandleForReading)
        defer { reader.close(); try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        let ready = Data("{\"event\":\"ready\"}\n".utf8)
        try pipe.fileHandleForWriting.write(contentsOf: ready)
        let completed = expectation(description: "available short frame, without waiting for EOF or8192bytes")
        let result = LocalKeywordPipeTestResult()
        DispatchQueue.global().async { result.set(reader.next()); completed.fulfill() }
        let beforeEOF = XCTWaiter.wait(for: [completed], timeout: 0.5)
        // Also unblock a regressed counted reader before reporting failure.
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(beforeEOF, .completed)
        guard case .bytes(let actual)? = result.value else { return XCTFail("The short READY frame was not delivered") }
        XCTAssertEqual(actual, ready)
    }

    func testEmptyPipeAndClosedReaderNeverWaitOrReadAReusedDescriptor() throws {
        let pipe = Pipe()
        let reader = try LocalKeywordPipeReader(handle: pipe.fileHandleForReading)
        defer { reader.close(); try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        guard case .idle = reader.next() else { return XCTFail("An empty open pipe should be nonblocking") }
        reader.close()
        try pipe.fileHandleForWriting.write(contentsOf: Data([42]))
        guard case .idle = reader.next() else { return XCTFail("A closed reader must not touch any descriptor") }
        XCTAssertEqual(try pipe.fileHandleForReading.read(upToCount: 1), Data([42]))
    }

    func testTransportTimeoutDistinguishesWriteBackpressureFromMissingReply() {
        let metrics = LocalKeywordTransportMetrics()
        metrics.queued(id: "first", bytes: 192_000, now: 10)
        metrics.timedOut(id: "first", now: 18)
        XCTAssertEqual(metrics.diagnostics(now: 19)["transportPhase"] as? String, "write_timed_out")
        XCTAssertEqual(metrics.diagnostics(now: 19)["lastRequestElapsedMs"] as? Double, 8_000)

        metrics.queued(id: "second", bytes: 96_000, now: 20)
        metrics.written(id: "second", now: 20.25)
        metrics.read(bytes: 300, now: 20.5)
        metrics.timedOut(id: "second", now: 28)
        let snapshot = metrics.diagnostics(now: 29)
        XCTAssertEqual(snapshot["transportPhase"] as? String, "reply_timed_out")
        XCTAssertEqual(snapshot["lastWriteMs"] as? Double, 250)
        XCTAssertEqual(snapshot["lastPipeReadAgeMs"] as? Double, 8_500)
        XCTAssertFalse(snapshot.values.contains { ($0 as? String) == "second" })
    }

    func testLateWriteCallbacksNeverRegressAReplyOrMutateANewerRequest() {
        let metrics = LocalKeywordTransportMetrics()
        metrics.queued(id: "first", bytes: 100, now: 1)
        metrics.replied(id: "first", now: 1.5)
        metrics.written(id: "first", now: 1.25)
        XCTAssertEqual(metrics.diagnostics(now: 2)["transportPhase"] as? String, "replied")
        XCTAssertEqual(metrics.diagnostics(now: 2)["lastResponseMs"] as? Double, 500)

        metrics.queued(id: "second", bytes: 200, now: 2)
        metrics.written(id: "first", now: 2.25)
        metrics.replied(id: "first", now: 2.5)
        metrics.timedOut(id: "first", now: 10)
        let snapshot = metrics.diagnostics(now: 3)
        XCTAssertEqual(snapshot["transportPhase"] as? String, "writing")
        XCTAssertEqual(snapshot["lastRequestBytes"] as? Int, 200)
        XCTAssertNil(snapshot["lastWriteMs"])
        XCTAssertNil(snapshot["lastResponseMs"])
    }

    func testSilenceNeverSchedulesInferenceAndRAMWindowsStayBounded() {
        var gate = LocalKeywordWindowGate()
        for _ in 0..<600 { XCTAssertNil(gate.append(chunk(0.05, dbFS: -80))) }
        var count = 0
        for _ in 0..<100 {
            if let frame = gate.append(chunk(0.05, dbFS: -18)) {
                count += 1
                XCTAssertLessThanOrEqual(frame.pcm16.count, 3 * 24_000 * 2)
                XCTAssertEqual(frame.endSample, gate.totalSamples)
                XCTAssertGreaterThanOrEqual(frame.firstSample, 0)
            }
        }
        XCTAssertGreaterThan(count, 1)
        XCTAssertLessThanOrEqual(count, 7, "Continuous voice is coalesced, not inferred per microphone packet")
    }

    func testShortNameGetsOneCompleteTailWindowAfterAnEarlyPartialWindow() {
        var gate = LocalKeywordWindowGate()
        var voiced: [LocalKeywordFrame] = []
        for _ in 0..<16 { if let frame = gate.append(chunk(0.05, dbFS: -15)) { voiced.append(frame) } }
        var tail: [LocalKeywordFrame] = []
        for _ in 0..<80 { if let frame = gate.append(chunk(0.05, dbFS: -80)) { tail.append(frame) } }
        XCTAssertEqual(voiced.count, 1)
        XCTAssertEqual(tail.count, 1)
        XCTAssertGreaterThan(tail[0].endSample, voiced[0].endSample)
        XCTAssertEqual(tail[0].sampleRate, 24_000)
        XCTAssertTrue(tail[0].isSpeechTail)
        XCTAssertFalse(voiced[0].isSpeechTail)
    }

    func testSteadyRoomNoiseDoesNotBecomePermanentInference() {
        var gate = LocalKeywordWindowGate()
        var first = 0, later = 0
        for index in 0..<400 {
            if gate.append(chunk(0.05, dbFS: -36)) != nil {
                if index < 120 { first += 1 } else { later += 1 }
            }
        }
        XCTAssertLessThan(first, 8)
        XCTAssertEqual(later, 0, "A learned fan/noise floor must not drive the model in idle")
    }

    func testSourceOffsetsRemainAbsoluteAfterWindowEviction() {
        var gate = LocalKeywordWindowGate()
        for _ in 0..<200 { _ = gate.append(chunk(0.05, dbFS: -80)) }
        var last: LocalKeywordFrame?
        for _ in 0..<100 { if let frame = gate.append(chunk(0.05, dbFS: -18)) { last = frame } }
        XCTAssertGreaterThan(try! XCTUnwrap(last).firstSample, 10 * 24_000)
    }

    func testFrameIsOneBoundedJSONLineWithNoAudioFile() throws {
        let frame = LocalKeywordFrame(id: UUID().uuidString, firstSample: 72_000, pcm16: Data([1, 0, 2, 0]))
        let bytes = try LocalKeywordProtocol.encode(frame)
        XCTAssertEqual(bytes.last, 10)
        XCTAssertEqual(bytes.filter { $0 == 10 }.count, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(json["sampleRate"] as? Int, 24_000)
        XCTAssertEqual(json["firstSample"] as? Int, 72_000)
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(json["pcm16"] as? String)), frame.pcm16)
        XCTAssertThrowsError(try LocalKeywordProtocol.encode(.init(id: frame.id, firstSample: 0, pcm16: Data([0]))))
        XCTAssertThrowsError(try LocalKeywordProtocol.encode(.init(id: frame.id, firstSample: 0,
            pcm16: Data(repeating: 0, count: (LocalKeywordProtocol.maximumSamples + 1) * 2))))
    }

    func testResponseRequiresExactIdentityNameAndSourceTimestampBounds() throws {
        let frame = LocalKeywordFrame(id: UUID().uuidString, firstSample: 240_000, pcm16: Data(repeating: 0, count: 48_000))
        var json: [String: Any] = ["event": "result", "id": frame.id, "recognized": true,
            "keyword": "Доппико", "keywordStartSample": 244_000, "keywordEndSample": 252_000, "hasWords": true,
            "lastWordStartSample": 254_000,
            "speechEndSample": 260_000, "hasCommandWords": true, "confidence": 0.8, "computeMs": 400.0, "sampleRate": 24_000]
        let observation = try LocalKeywordProtocol.observation(json, for: frame)
        XCTAssertEqual(observation.keywordEndTime, 10.5)
        XCTAssertEqual(observation.keywordStartTime, 244_000 / 24_000.0)
        XCTAssertEqual(observation.lastWordStartTime, 254_000 / 24_000.0)
        XCTAssertTrue(observation.hasCommandWords)
        json["id"] = UUID().uuidString
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["id"] = frame.id; json["keyword"] = "Дополнительно"
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["keyword"] = "Доппико"; json["keywordEndSample"] = frame.endSample + 1
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["keywordEndSample"] = true
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["keywordEndSample"] = 252_000; json["keywordStartSample"] = 252_000
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["keywordStartSample"] = 239_999
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["keywordStartSample"] = 244_000; json["confidence"] = 0.749
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["confidence"] = LocalKeywordProtocol.minimumConfidence
        XCTAssertTrue(try LocalKeywordProtocol.observation(json, for: frame).recognized)
    }

    func testPostWakeWordsAreReportedWithoutAnyTranscript() throws {
        let frame = LocalKeywordFrame(id: UUID().uuidString, firstSample: 24_000, pcm16: Data(repeating: 0, count: 48_000))
        let json: [String: Any] = ["event": "result", "id": frame.id, "recognized": false,
            "keyword": "", "keywordEndSample": NSNull(), "hasWords": true,
            "speechEndSample": 40_000, "lastWordStartSample": 32_000,
            "hasCommandWords": false, "confidence": 0.0, "computeMs": 250.0, "sampleRate": 24_000]
        let observation = try LocalKeywordProtocol.observation(json, for: frame)
        XCTAssertNil(observation.keywordEndSample)
        XCTAssertTrue(observation.hasWords)
        XCTAssertEqual(observation.speechEndTime, 40_000 / 24_000.0)
        XCTAssertEqual(observation.lastWordStartTime, 32_000 / 24_000.0)
    }

    func testWordOnsetsAreOptionalButNeverAcceptedOutsideRealWordBounds() throws {
        let frame = LocalKeywordFrame(id: UUID().uuidString, firstSample: 24_000,
                                     pcm16: Data(repeating: 0, count: 48_000))
        var json: [String: Any] = ["event": "result", "id": frame.id, "sampleRate": 24_000,
            "recognized": false, "keyword": "", "keywordEndSample": NSNull(),
            "hasWords": true, "speechEndSample": 40_000, "hasCommandWords": false,
            "confidence": 0.0, "computeMs": 250.0]
        XCTAssertNil(try LocalKeywordProtocol.observation(json, for: frame).lastWordStartTime)
        for invalid in [23_999, 40_000, true, 32_000.5] as [Any] {
            json["lastWordStartSample"] = invalid
            XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        }
        json["lastWordStartSample"] = 32_000
        json["hasWords"] = false
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
        json["lastWordStartSample"] = NSNull()
        json["keywordStartSample"] = 25_000
        XCTAssertThrowsError(try LocalKeywordProtocol.observation(json, for: frame))
    }

    func testAnEarlyNameCandidateRequiresRealQuietTailOrFollowingWords() throws {
        let id = UUID().uuidString
        let pcm = Data(repeating: 0, count: 48_000)
        var response: [String: Any] = ["event": "result", "id": id, "sampleRate": 24_000,
            "recognized": true, "keyword": "Доппико", "keywordEndSample": 12_000,
            "hasWords": false, "hasCommandWords": false, "speechEndSample": 12_000,
            "confidence": 0.9, "computeMs": 250.0]
        let partial = LocalKeywordFrame(id: id, firstSample: 0, pcm16: pcm)
        XCTAssertFalse(try LocalKeywordProtocol.observation(response, for: partial).activationConfirmed)
        let final = LocalKeywordFrame(id: id, firstSample: 0, pcm16: pcm, isSpeechTail: true)
        XCTAssertTrue(try LocalKeywordProtocol.observation(response, for: final).activationConfirmed)
        response["hasWords"] = true; response["hasCommandWords"] = true; response["speechEndSample"] = 20_000
        XCTAssertTrue(try LocalKeywordProtocol.observation(response, for: partial).activationConfirmed)
    }

    func testDelayedNamePreservesAlreadySpokenCommandAndWakeOnlyStaysQuiet() {
        var ring = WakeAudioRing(duration: 5)
        for _ in 0..<10 { ring.append(chunk(0.05, dbFS: -15)) } // name ends at .5
        for _ in 0..<12 { ring.append(chunk(0.05, dbFS: -18)) } // command already spoken
        for _ in 0..<10 { ring.append(chunk(0.05, dbFS: -80)) } // result arrives at1.6
        var policy = WakeWordPolicy()
        policy.begin(wakeTime: 0.5, deliveredAt: ring.endTime, requiresFreshSpeech: false, requiresWords: true)
        policy.markCommandWords()
        for entry in ring.chunks(since: 0.5) {
            policy.observeBufferedAudio(dbFS: entry.chunk.dbFS, endingAt: entry.endingAt, duration: entry.chunk.duration)
        }
        XCTAssertTrue(policy.hasCommandSpeech)
        XCTAssertGreaterThan(ring.pcm(since: 0.5).count, 24_000)
        XCTAssertEqual(policy.observe(dbFS: -80, endingAt: 2.3, duration: 0.1), .submit)

        var nameOnly = WakeWordPolicy()
        nameOnly.begin(wakeTime: 0.5, deliveredAt: 1.6, requiresFreshSpeech: false, requiresWords: true)
        XCTAssertEqual(nameOnly.observe(dbFS: -80, endingAt: 4.6, duration: 0.05), .none)
        XCTAssertEqual(nameOnly.observe(dbFS: -80, endingAt: 5.7, duration: 0.05), .quietCancel)
        XCTAssertFalse(nameOnly.hasCommandWords)
    }
}

private final class LocalKeywordPipeTestResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: LocalKeywordPipeReader.Chunk?
    var value: LocalKeywordPipeReader.Chunk? { lock.withLock { stored } }
    func set(_ value: LocalKeywordPipeReader.Chunk) { lock.withLock { stored = value } }
}
