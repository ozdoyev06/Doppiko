import Foundation
import XCTest
@testable import Doppiko

final class StableSpeechContractTests: XCTestCase {
    private func event(_ type: String, _ values: [String: Any] = [:]) throws -> String {
        var object = values; object["type"] = type
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
    }
    private func feed(_ event: String, into stream: inout SpeechAudioStreamAccumulator) throws -> Data? {
        _ = try stream.consume(line: "data: " + event)
        return try stream.consume(line: "")
    }
    private func delta(_ bytes: Data) throws -> String {
        try event("speech.audio.delta", ["audio": bytes.base64EncodedString()])
    }
    private func done(_ usage: [String: Any]? = nil) throws -> String {
        try event("speech.audio.done", usage.map { ["usage": $0] } ?? [:])
    }

    func testContractKeepsVoiceAndDeliveryStableAcrossLanguagesAndWording() throws {
        let contract = StableSpeechContract(model: " gpt-4o-mini-tts-2025-12-15 ", voice: " MARIN\n")
        XCTAssertEqual(contract.model, "gpt-4o-mini-tts-2025-12-15")
        XCTAssertEqual(contract.voice, "marin")
        for text in ["Готово.", "WOW!!!", "  Done.\n", "Bonjour."] {
            let payload = contract.payload(for: text)
            XCTAssertEqual(payload["model"] as? String, contract.model)
            XCTAssertEqual(payload["voice"] as? String, "marin")
            XCTAssertEqual(payload["input"] as? String, text)
            XCTAssertEqual(payload["instructions"] as? String, StableSpeechContract.instructions)
            XCTAssertEqual(payload["speed"] as? Double, 1)
            XCTAssertEqual(payload["response_format"] as? String, "pcm")
            XCTAssertEqual(payload["stream_format"] as? String, "sse")
        }
        XCTAssertEqual(StableSpeechContract(model: contract.model, voice: "unsupported").voice, "marin")
    }

    func testCacheIdentityIncludesModelVoiceAndExactText() {
        let first = StableSpeechContract(model: "model-a", voice: "marin")
        XCTAssertEqual(first.cacheKey(for: "Готово."), first.cacheKey(for: "Готово."))
        XCTAssertEqual(first.cacheKey(for: "Готово.").count, 64)
        XCTAssertNotEqual(first.cacheKey(for: "Готово."), first.cacheKey(for: "Готово. "))
        XCTAssertNotEqual(first.cacheKey(for: "Готово."), StableSpeechContract(model: "model-b", voice: "marin").cacheKey(for: "Готово."))
        XCTAssertNotEqual(first.cacheKey(for: "Готово."), StableSpeechContract(model: "model-a", voice: "cedar").cacheKey(for: "Готово."))
    }

    func testNaturalDeliveryVersionDoesNotReuseThePreviousRigidStyleCache() {
        let contract = StableSpeechContract(model: "gpt-4o-mini-tts-2025-12-15", voice: "marin")
        XCTAssertEqual(StableSpeechContract.version, 2)
        XCTAssertTrue(StableSpeechContract.instructions.contains("natural, neutral conversational intonation"))
        XCTAssertFalse(StableSpeechContract.instructions.contains("same neutral, natural speaking register, pitch and tempo"))
        XCTAssertEqual(contract.speed, 1)
        // Exact v1 key for this model/voice/text, before natural delivery.
        XCTAssertNotEqual(contract.cacheKey(for: "Готово."), "6e60cb7edf1112ac396e6e8547cc0a6cfe8a516e3c74c052e87ad6fa70a52fde")
    }

    @MainActor
    func testReservationCoversOutputHeadroomAndInstructionInput() {
        let contract = StableSpeechContract(model: "mini", voice: "marin")
        let text = "Готово."
        let expected = (Double(OpenAIClient.speechOutputTokenLimit(for: text)) * 12
                        + Double(text.utf8.count + StableSpeechContract.instructions.utf8.count + 1024) * 0.60) / 1_000_000
        XCTAssertEqual(contract.reservation(for: text), expected, accuracy: 1e-12)
        XCTAssertGreaterThan(contract.reservation(for: text), 0.0007362)
    }

    func testProbeEventShapeUsageAndNoReplayAtEOF() throws {
        var stream = SpeechAudioStreamAccumulator()
        let audio = Data([0, 1, 2, 3])
        XCTAssertEqual(try feed(delta(audio), into: &stream), audio)
        _ = try stream.consume(line: "event: speech.audio.done")
        _ = try stream.consume(line: "data: " + done(["input_tokens": 27, "output_tokens": 60, "total_tokens": 87]))
        let result = try stream.finish() // terminal frame has no final blank line
        XCTAssertEqual(result.pcm, audio)
        XCTAssertEqual(try XCTUnwrap(result.cost), 0.0007362, accuracy: 1e-12)
        XCTAssertTrue(stream.isComplete)
        XCTAssertNil(try stream.consume(line: "data: [DONE]"))
        XCTAssertNil(try stream.consume(line: ""))
        XCTAssertNil(try stream.consume(line: ""))
        XCTAssertEqual(try stream.finish().pcm, audio)
    }

    func testEmptyDeltaIsHarmlessButDoesNotProveCompletion() throws {
        var stream = SpeechAudioStreamAccumulator()
        XCTAssertNil(try feed(delta(Data()), into: &stream))
        XCTAssertEqual(try feed(delta(Data([0, 1])), into: &stream), Data([0, 1]))
        _ = try feed(done(), into: &stream)
        XCTAssertEqual(try stream.finish().pcm, Data([0, 1]))
    }

    func testOddDeltaBoundariesEmitOnlyCompleteSamples() throws {
        var stream = SpeechAudioStreamAccumulator()
        XCTAssertNil(try feed(delta(Data([1])), into: &stream))
        XCTAssertEqual(try feed(delta(Data([2, 3])), into: &stream), Data([1, 2]))
        XCTAssertEqual(try feed(delta(Data([4])), into: &stream), Data([3, 4]))
        XCTAssertNil(try feed(done(), into: &stream))
        let result = try stream.finish()
        XCTAssertEqual(result.pcm, Data([1, 2, 3, 4]))
        XCTAssertNil(result.cost)
    }

    func testEveryUTF8SplitPreservesMultilineSSEAndAudio() throws {
        let first = try delta(Data([0, 1, 2, 3]))
        let terminal = try done(["input_tokens": 27, "output_tokens": 60, "total_tokens": 87])
        let split = try XCTUnwrap(terminal.firstIndex(of: ","))
        let wire = Data((": комментарий 👋\r\n\r\nevent: speech.audio.delta\r\ndata: \(first)\r\n\r\n"
            + "event: speech.audio.done\r\ndata: \(terminal[...split])\r\ndata: \(terminal[terminal.index(after: split)...])\r\n\r\ndata: [DONE]\r\n\r\n").utf8)
        for boundary in 0...wire.count {
            var framer = ResponseByteLineFramer(), stream = SpeechAudioStreamAccumulator(), emitted = Data()
            for packet in [Data(wire.prefix(boundary)), Data(wire.dropFirst(boundary))] {
                for byte in packet {
                    if let line = try framer.consume(byte: byte), let chunk = try stream.consume(line: line) { emitted.append(chunk) }
                }
            }
            if let line = try framer.flush(), let chunk = try stream.consume(line: line) { emitted.append(chunk) }
            let result = try stream.finish()
            XCTAssertEqual(emitted, Data([0, 1, 2, 3]), "split \(boundary)")
            XCTAssertEqual(result.pcm, emitted)
            XCTAssertEqual(try XCTUnwrap(result.cost), 0.0007362, accuracy: 1e-12)
        }
    }

    func testIncompleteDoneMarkerEmptyAndOddFinalAudioAreRejected() throws {
        var partial = SpeechAudioStreamAccumulator()
        _ = try feed(delta(Data([0, 1])), into: &partial)
        _ = try partial.consume(line: "data: [DONE]")
        _ = try partial.consume(line: "")
        XCTAssertThrowsError(try partial.finish())
        var empty = SpeechAudioStreamAccumulator()
        _ = try feed(done(), into: &empty)
        XCTAssertThrowsError(try empty.finish())
        var odd = SpeechAudioStreamAccumulator()
        _ = try feed(delta(Data([1])), into: &odd)
        _ = try feed(done(), into: &odd)
        XCTAssertThrowsError(try odd.finish())
    }

    func testMalformedBase64JSONErrorAndPostTerminalAudioPermanentlyFail() throws {
        for invalid in ["{", try event("speech.audio.delta", ["audio": "!!!!"]),
                        try event("error", ["error": ["message": "Do not expose provider error text"]])] {
            var stream = SpeechAudioStreamAccumulator()
            XCTAssertThrowsError(try feed(invalid, into: &stream))
            XCTAssertThrowsError(try stream.finish())
        }
        var stream = SpeechAudioStreamAccumulator()
        _ = try feed(delta(Data([0, 1])), into: &stream)
        _ = try feed(done(), into: &stream)
        XCTAssertThrowsError(try feed(delta(Data([2, 3])), into: &stream))
        XCTAssertThrowsError(try stream.finish())
    }

    func testUnknownUsageKeepsReservationAndInvalidUsageFails() throws {
        for usage in [nil, [:], ["input_tokens": 27], ["input_tokens": 27, "output_tokens": 0]] as [[String: Any]?] {
            var stream = SpeechAudioStreamAccumulator()
            _ = try feed(delta(Data([0, 1])), into: &stream)
            _ = try feed(done(usage), into: &stream)
            XCTAssertNil(try stream.finish().cost)
        }
        for usage in [["input_tokens": -1, "output_tokens": 60], ["input_tokens": 27, "output_tokens": -1],
                      ["input_tokens": true, "output_tokens": 60], ["input_tokens": "27", "output_tokens": 60]] as [[String: Any]] {
            var stream = SpeechAudioStreamAccumulator()
            _ = try feed(delta(Data([0, 1])), into: &stream)
            XCTAssertThrowsError(try feed(done(usage), into: &stream))
            XCTAssertThrowsError(try stream.finish())
        }
        var nonfinite = SpeechAudioStreamAccumulator()
        _ = try feed(delta(Data([0, 1])), into: &nonfinite)
        XCTAssertThrowsError(try feed("{\"type\":\"speech.audio.done\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1e309}}", into: &nonfinite))
    }

    func testPCMBufferHasOnePointEightMegabyteBound() throws {
        var stream = SpeechAudioStreamAccumulator()
        _ = try feed(delta(Data(repeating: 0, count: 900_000)), into: &stream)
        XCTAssertThrowsError(try feed(delta(Data(repeating: 0, count: 900_002)), into: &stream))
        XCTAssertThrowsError(try stream.finish())
    }
}
