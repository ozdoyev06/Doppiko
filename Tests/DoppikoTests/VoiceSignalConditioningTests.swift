import AVFoundation
import Foundation
import XCTest
@testable import Doppiko

final class VoiceSignalConditioningTests: XCTestCase {
    func testQuietVaryingSpeechReceivesBoundedGainAndHealthySpeechStaysOriginal() {
        let quiet = decision(speech(amplitude: 0.012))
        XCTAssertTrue(quiet.hasSignal)
        XCTAssertTrue(quiet.shouldApplyGain)
        XCTAssertGreaterThanOrEqual(quiet.gain, 1.4)
        XCTAssertLessThanOrEqual(quiet.gain, 4)
        XCTAssertLessThanOrEqual(quiet.peak * quiet.gain, 0.920001)
        let healthy = decision(speech(amplitude: 0.4))
        XCTAssertTrue(healthy.hasSignal)
        XCTAssertEqual(healthy.gain, 1)
    }

    func testTransientPeakCapsGainWithoutClippingTheQuietRemainder() {
        var samples = speech(amplitude: 0.012)
        samples[samples.count / 2] = 0.3
        let result = decision(samples)
        XCTAssertGreaterThan(result.gain, 1)
        XCTAssertLessThanOrEqual(result.peak * result.gain, 0.920001)
        samples[samples.count / 2] = 0.98
        XCTAssertEqual(decision(samples).gain, 1)
    }

    func testDigitalSilenceDCAndAmplitudeModulatedToneAreNeverAmplified() {
        let silence = decision([Float](repeating: 0, count: 48_000))
        XCTAssertFalse(silence.hasSignal)
        XCTAssertEqual(silence.gain, 1)
        XCTAssertEqual(decision([Float](repeating: 0.01, count: 48_000)).gain, 1)
        let tone = (0..<48_000).map { index -> Float in
            let time = Double(index) / 24_000
            let modulation = sin(Double.pi * time * 2)
            let envelope = 0.001 + 0.015 * modulation * modulation
            let phase = 2 * Double.pi * 440 * time
            return Float(envelope * sin(phase))
        }
        XCTAssertEqual(decision(tone).gain, 1)
    }

    func testVaryingWhiteDigitalNoiseDoesNotReceiveSpeechGain() {
        var seed: UInt64 = 0xD099_1C0
        var noise = [Float]()
        for index in 0..<48_000 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let random = Double(seed >> 32) / Double(UInt32.max) * 2 - 1
            let envelope = index % 12_000 < 4_000 ? 0.001 : 0.018
            noise.append(Float(random * envelope))
        }
        let result = decision(noise)
        XCTAssertTrue(result.hasSignal)
        XCTAssertEqual(result.gain, 1)
    }

    func testNonfiniteSamplesNeverProduceGainOrNonfiniteDiagnostics() throws {
        var samples = speech(amplitude: 0.01)
        samples[100] = .nan; samples[200] = .infinity
        let result = decision(samples)
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.gain, 1)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: result.diagnostics))
    }

    func testAnalysisIsIndependentOfFileReadBlockBoundaries() {
        let samples = speech(amplitude: 0.012)
        let whole = decision(samples)
        var analysis = VoiceSignalAnalysis(sampleRate: 24_000)
        samples.withUnsafeBufferPointer { pointer in
            for start in stride(from: 0, to: samples.count, by: 137) {
                analysis.consume(UnsafeBufferPointer(start: pointer.baseAddress! + start,
                    count: min(137, samples.count - start)))
            }
        }
        let streamed = analysis.finish()
        XCTAssertEqual(streamed.gain, whole.gain)
        XCTAssertEqual(streamed.sampleCount, whole.sampleCount)
        XCTAssertEqual(streamed.rms, whole.rms)
    }

    func testQuietNativeRatePCMBecomesCompactFinalizedAACWithWholeDuration() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("input.wav")
        let samples = speech(amplitude: 0.012, rate: 48_000, seconds: 4)
        try writePCM(samples, rate: 48_000, to: url)
        let original = try Data(contentsOf: url)
        let result = try VoiceSignalConditioning.prepare(url: url, duration: 4, original: original)
        XCTAssertEqual(result.diagnostics["signalConditioning"] as? String, "quiet_gain")
        XCTAssertEqual(result.recording.fileName, "voice.m4a")
        XCTAssertEqual(result.recording.duration, 4)
        XCTAssertLessThan(result.recording.data.count, original.count / 4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["input.wav"],
                       "The normalized intermediate recording must be deleted")

        let encoded = directory.appendingPathComponent("verify.m4a")
        try result.recording.data.write(to: encoded)
        let file = try AVAudioFile(forReading: encoded, commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
        XCTAssertLessThanOrEqual(abs(file.length - AVAudioFramePosition(samples.count)), 2_048,
                                "Keep the encoder tail and complete held command")
        let decoded = try readDecision(file)
        XCTAssertGreaterThan(decoded.rms / decision(samples, rate: 48_000).rms, 2.5)
        XCTAssertLessThanOrEqual(decoded.peak, 0.95)
    }

    func testHealthyRecordingBytesStayIdenticalAndDigitalSilenceIsActionable() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let healthy = directory.appendingPathComponent("healthy.wav")
        try writePCM(speech(amplitude: 0.4), rate: 24_000, to: healthy)
        let original = try Data(contentsOf: healthy)
        let result = try VoiceSignalConditioning.prepare(url: healthy, duration: 2, original: original)
        XCTAssertEqual(result.recording.data, original)
        XCTAssertEqual(result.diagnostics["signalConditioning"] as? String, "original")
        let silent = directory.appendingPathComponent("silent.wav")
        try writePCM([Float](repeating: 0, count: 24_000), rate: 24_000, to: silent)
        XCTAssertThrowsError(try VoiceSignalConditioning.prepare(url: silent, duration: 1,
            original: Data(contentsOf: silent))) { error in
            XCTAssertEqual(error as? VoiceCaptureError, .noSignal)
        }
    }

    private func decision(_ samples: [Float], rate: Double = 24_000) -> VoiceSignalDecision {
        var analysis = VoiceSignalAnalysis(sampleRate: rate)
        samples.withUnsafeBufferPointer { analysis.consume($0) }
        return analysis.finish()
    }

    private func speech(amplitude: Double, rate: Int = 24_000, seconds: Int = 2) -> [Float] {
        (0..<(rate * seconds)).map { index -> Float in
            let time = Double(index) / Double(rate)
            let cycle = time.truncatingRemainder(dividingBy: 0.6)
            guard cycle > 0.09, cycle < 0.53 else { return 0 }
            let envelope = pow(sin(Double.pi * (cycle - 0.09) / 0.44), 2)
            let pitchTime = 130 * time + 5 * sin(2 * Double.pi * 0.8 * time)
            let phase = 2 * Double.pi * pitchTime
            let carrier = 0.7 * sin(phase) + 0.2 * sin(2 * phase) + 0.1 * sin(3 * phase)
            return Float(amplitude * envelope * carrier)
        }
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("doppiko-signal-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return url
    }

    private func writePCM(_ samples: [Float], rate: Double, to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                               channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    private func readDecision(_ file: AVAudioFile) throws -> VoiceSignalDecision {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192))
        var analysis = VoiceSignalAnalysis(sampleRate: file.processingFormat.sampleRate)
        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            analysis.consume(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        }
        return analysis.finish()
    }
}
