import Foundation

/// Applies the same conservative quiet-speech gain as manual recording to
/// mono signed 16-bit PCM, in memory and without trimming any audio samples.
enum VoicePCMConditioning {
    struct Result {
        let pcm: Data
        let decision: VoiceSignalDecision
        var diagnostics: [String: Any] {
            var values = decision.diagnostics
            values["signalConditioning"] = decision.shouldApplyGain ? "quiet_gain" : "original"
            return values
        }
    }

    static func prepare(_ pcm: Data, sampleRate: Double = 24_000) -> Result {
        var analysis = VoiceSignalAnalysis(sampleRate: sampleRate)
        guard pcm.count.isMultiple(of: 2) else {
            return .init(pcm: pcm, decision: analysis.finish())
        }
        var floats = [Float](repeating: 0, count: 8_192)
        pcm.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count / 2 {
                let count = min(floats.count, bytes.count / 2 - offset)
                for index in 0..<count {
                    floats[index] = Float(sample(bytes, at: offset + index)) / 32_768
                }
                floats.withUnsafeBufferPointer {
                    analysis.consume(UnsafeBufferPointer(start: $0.baseAddress, count: count))
                }
                offset += count
            }
        }
        let decision = analysis.finish()
        guard decision.shouldApplyGain else { return .init(pcm: pcm, decision: decision) }
        let gain = min(4, decision.gain)
        let peakLimit = Int(0.92 * 32_768)
        var amplified = pcm
        amplified.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for index in 0..<(bytes.count / 2) {
                let original = Int16(bitPattern: UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8)
                let value = max(-peakLimit, min(peakLimit, Int((Double(original) * gain).rounded())))
                let encoded = UInt16(bitPattern: Int16(value))
                bytes[index * 2] = UInt8(encoded & 0xff)
                bytes[index * 2 + 1] = UInt8(encoded >> 8)
            }
        }
        return .init(pcm: amplified, decision: decision)
    }

    private static func sample(_ bytes: UnsafeRawBufferPointer, at index: Int) -> Int16 {
        Int16(bitPattern: UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8)
    }
}
