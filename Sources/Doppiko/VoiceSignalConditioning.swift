import AVFoundation
import Foundation

/// Small, fixed-memory measurements of the recording itself. Quiet speech is
/// not discarded or shortened. Only digital silence is an empty input; an
/// uncertain signal simply keeps its original gain and encoding.
struct VoiceSignalAnalysis {
    let sampleRate: Double
    private var histogram = [Int](repeating: 0, count: 121)
    private var frameSamples = 0
    private var frameEnergy = 0.0
    private var frameCrossings = 0
    private var previous: Double = 0
    private var samples: Int64 = 0
    private var energy = 0.0
    private var peak = 0.0
    private var invalidSamples = 0
    private var measuredFrames = 0
    private var speechBandFrames = 0
    private var previousPositiveCrossing: Int64?
    private var periods = 0
    private var periodSum = 0.0
    private var periodSquared = 0.0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate.isFinite && (1...384_000).contains(sampleRate) ? sampleRate : 24_000
    }

    mutating func consume(_ input: UnsafeBufferPointer<Float>) {
        let frameLength = max(1, Int(sampleRate * 0.02))
        for raw in input {
            guard raw.isFinite else { invalidSamples += 1; continue }
            let value = Double(raw)
            samples += 1
            energy += value * value; frameEnergy += value * value
            peak = max(peak, abs(value))
            if (value > 0) != (previous > 0) { frameCrossings += 1 }
            if value > 0, previous <= 0 {
                if let last = previousPositiveCrossing {
                    let period = Double(samples - last)
                    if period >= 4, period <= sampleRate / 40 {
                        periods += 1; periodSum += period; periodSquared += period * period
                    }
                }
                previousPositiveCrossing = samples
            }
            previous = value
            frameSamples += 1
            if frameSamples >= frameLength { finishFrame() }
        }
    }

    mutating func finish() -> VoiceSignalDecision {
        if frameSamples > 0 { finishFrame() }
        func percentile(_ fraction: Double) -> Double {
            let threshold = max(1, Int(ceil(Double(measuredFrames) * fraction)))
            var count = 0
            for index in histogram.indices {
                count += histogram[index]
                if count >= threshold { return Double(index - 120) }
            }
            return -120
        }
        let quiet = percentile(0.2), active = percentile(0.8)
        let meanPeriod = periods > 0 ? periodSum / Double(periods) : 0
        let periodDeviation = periods > 0
            ? sqrt(max(0, periodSquared / Double(periods) - meanPeriod * meanPeriod)) : 0
        let stationaryTone = periods >= 12 && meanPeriod > 0 && periodDeviation / meanPeriod < 0.025
        // Conservative eligibility, not a speech recognizer: white digital
        // noise, DC, constant fan/tone and an empty input never receive gain.
        // A quiet uncertain recording is still uploaded intact at unity gain.
        let variableSignal = measuredFrames >= 5 && active - quiet >= 6
            && speechBandFrames >= 3 && !stationaryTone && active > -68
        let desired = pow(10, (-24 - active) / 20)
        let headroom = peak > 0 ? 0.92 / peak : 1
        let proposed = min(4, desired, headroom)
        let gain = invalidSamples == 0 && variableSignal && active <= -30 && proposed >= 1.4 ? proposed : 1
        return .init(sampleCount: samples, invalidSamples: invalidSamples, peak: peak,
                     rms: samples > 0 ? sqrt(energy / Double(samples)) : 0,
                     activeDBFS: active, envelopeRangeDB: active - quiet, gain: gain)
    }

    private mutating func finishFrame() {
        let rms = sqrt(frameEnergy / Double(max(1, frameSamples)))
        let db = VoiceSignalDecision.dbFS(rms)
        histogram[min(120, max(0, Int(db.rounded()) + 120))] += 1
        measuredFrames += 1
        let crossingRate = Double(frameCrossings) / Double(max(1, frameSamples))
        if db > -80, frameCrossings > 0, crossingRate < 0.28 { speechBandFrames += 1 }
        frameSamples = 0; frameEnergy = 0; frameCrossings = 0
    }
}

struct VoiceSignalDecision {
    let sampleCount: Int64
    let invalidSamples: Int
    let peak: Double
    let rms: Double
    let activeDBFS: Double
    let envelopeRangeDB: Double
    let gain: Double
    var hasSignal: Bool { sampleCount > 0 && peak > 0.00001 }
    var isValid: Bool { invalidSamples == 0 && peak.isFinite && rms.isFinite && gain.isFinite }
    var shouldApplyGain: Bool { isValid && hasSignal && gain > 1 }
    static func dbFS(_ amplitude: Double) -> Double {
        amplitude.isFinite && amplitude > 0 ? max(-120, min(0, 20 * log10(amplitude))) : -120
    }
    var diagnostics: [String: Any] {
        ["signalPeakDBFS": Self.dbFS(peak), "signalRMSDBFS": Self.dbFS(rms),
         "signalActiveDBFS": activeDBFS, "signalRangeDB": envelopeRangeDB,
         "signalGainDB": 20 * log10(gain), "signalSamples": sampleCount,
         "signalInvalidSamples": invalidSamples]
    }
}

enum VoiceSignalConditioning {
    struct Result {
        let recording: VoiceRecording
        let diagnostics: [String: Any]
    }

    /// Read and encode in small blocks. Healthy recordings keep their original
    /// AAC bytes. A quiet recording receives at most +12 dB, capped below full
    /// scale, and remains AAC so long held commands do not become huge WAVs.
    static func prepare(url: URL, duration: TimeInterval, original: Data) throws -> Result {
        let unchanged = VoiceRecording(data: original, duration: duration,
                                       fileName: "voice.\(url.pathExtension.lowercased())")
        let input: AVAudioFile
        do { input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) }
        catch { return .init(recording: unchanged, diagnostics: ["signalConditioning": "unavailable"]) }
        let format = input.processingFormat
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            return .init(recording: unchanged, diagnostics: ["signalConditioning": "unsupported_format"])
        }
        var analysis = VoiceSignalAnalysis(sampleRate: format.sampleRate)
        while input.framePosition < input.length {
            try input.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            analysis.consume(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        let decision = analysis.finish()
        guard decision.isValid else { throw VoiceCaptureError.unavailable }
        guard decision.hasSignal else { throw VoiceCaptureError.noSignal }
        var diagnostic = decision.diagnostics
        guard decision.shouldApplyGain else {
            diagnostic["signalConditioning"] = "original"
            return .init(recording: unchanged, diagnostics: diagnostic)
        }
        let outputURL = url.deletingLastPathComponent()
            .appendingPathComponent("doppiko-conditioned-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        do {
            // Create privately before handing the file to AVFoundation. No
            // raw or normalized speech survives stop/cancel or an error.
            guard FileManager.default.createFile(atPath: outputURL.path, contents: Data(),
                attributes: [.posixPermissions: 0o600]) else {
                diagnostic["signalConditioning"] = "original_encoding_unavailable"
                diagnostic["signalGainDB"] = 0.0
                return .init(recording: unchanged, diagnostics: diagnostic)
            }
            try writeQuietRecording(input: input, buffer: buffer, outputURL: outputURL, gain: decision.gain)
            // The helper scope has released its AVAudioFile writer, finalizing
            // the AAC packet table and tail before reading the compact file.
            let data = try Data(contentsOf: outputURL)
            guard data.count >= 128 else { throw VoiceCaptureError.unavailable }
            diagnostic["signalConditioning"] = "quiet_gain"
            return .init(recording: .init(data: data, duration: duration, fileName: "voice.m4a"), diagnostics: diagnostic)
        } catch {
            // Gain is optional. An encoding/storage failure must not discard
            // a complete original recording that can still be transcribed.
            diagnostic["signalConditioning"] = "original_encoding_unavailable"
            diagnostic["signalGainDB"] = 0.0
            return .init(recording: unchanged, diagnostics: diagnostic)
        }
    }

    private static func writeQuietRecording(input: AVAudioFile, buffer: AVAudioPCMBuffer,
                                             outputURL: URL, gain: Double) throws {
        let format = input.processingFormat
        var settings = VoiceRecorderSettings.settings(for: outputURL, inputSampleRate: format.sampleRate)
        // AVAudioFile converts sample representation, not the sample rate.
        // Keep a recovered native-rate WAV's rate while producing compact AAC.
        settings[AVSampleRateKey] = format.sampleRate
        let output = try AVAudioFile(forWriting: outputURL, settings: settings,
                                    commonFormat: .pcmFormatFloat32, interleaved: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
        input.framePosition = 0
        while input.framePosition < input.length {
            try input.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            for index in 0..<Int(buffer.frameLength) {
                channel[index] = Float(max(-0.92, min(0.92, Double(channel[index]) * gain)))
            }
            try output.write(from: buffer)
        }
    }
}
