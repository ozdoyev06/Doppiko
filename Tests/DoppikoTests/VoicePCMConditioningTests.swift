import Foundation
import XCTest
@testable import Doppiko

final class VoicePCMConditioningTests: XCTestCase {
    func testQuietSpeechGetsBoundedGainWithoutDroppingAnySamples() {
        let original = pcm(speech(amplitude: 0.012))
        let result = VoicePCMConditioning.prepare(original)
        XCTAssertTrue(result.decision.shouldApplyGain)
        XCTAssertEqual(result.pcm.count, original.count)
        XCTAssertEqual(result.decision.sampleCount, Int64(original.count / 2))
        XCTAssertLessThanOrEqual(result.decision.gain, 4)
        let input = samples(original), output = samples(result.pcm)
        XCTAssertLessThanOrEqual(output.map { abs(Double($0)) / 32_768 }.max()!, 0.92)
        XCTAssertGreaterThan(energy(output) / energy(input), 2)
        for index in input.indices {
            let expected = Int16((Double(input[index]) * result.decision.gain).rounded())
            XCTAssertEqual(output[index], expected, "Keep the position of every original sample")
        }
    }

    func testHealthySpeechAndNoiseKeepTheirExactOriginalBytes() {
        let healthy = pcm(speech(amplitude: 0.4))
        XCTAssertEqual(VoicePCMConditioning.prepare(healthy).pcm, healthy)
        var seed: UInt64 = 0xD099_1C0
        let noise = pcm((0..<48_000).map { index -> Float in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let random = Double(seed >> 32) / Double(UInt32.max) * 2 - 1
            return Float(random * (index % 12_000 < 4_000 ? 0.001 : 0.018))
        })
        let result = VoicePCMConditioning.prepare(noise)
        XCTAssertTrue(result.decision.hasSignal)
        XCTAssertEqual(result.decision.gain, 1)
        XCTAssertEqual(result.pcm, noise)
    }

    func testSilenceAndMalformedPCMStayUnchangedWithoutProducingSpeech() {
        let silence = Data(repeating: 0, count: 48_000)
        let result = VoicePCMConditioning.prepare(silence)
        XCTAssertFalse(result.decision.hasSignal)
        XCTAssertEqual(result.decision.gain, 1)
        XCTAssertEqual(result.pcm, silence)
        let malformed = VoicePCMConditioning.prepare(Data([1]))
        XCTAssertFalse(malformed.decision.hasSignal)
        XCTAssertEqual(malformed.pcm, Data([1]))
    }

    func testAHighTransientLimitsGainBefore16BitEncoding() {
        var input = speech(amplitude: 0.012)
        input[input.count / 2] = 0.3
        let result = VoicePCMConditioning.prepare(pcm(input))
        XCTAssertGreaterThan(result.decision.gain, 1)
        XCTAssertLessThanOrEqual(samples(result.pcm).map { abs(Double($0)) / 32_768 }.max()!, 0.92)
        input[input.count / 2] = 0.98
        let original = pcm(input)
        XCTAssertEqual(VoicePCMConditioning.prepare(original).pcm, original)
    }

    private func energy(_ values: [Int16]) -> Double {
        values.reduce(0) { $0 + Double($1) * Double($1) }
    }

    private func pcm(_ input: [Float]) -> Data {
        var data = Data(capacity: input.count * 2)
        for value in input {
            let bits = UInt16(bitPattern: Int16((max(-1, min(0.9999, value)) * 32_768).rounded()))
            data.append(UInt8(bits & 0xff)); data.append(UInt8(bits >> 8))
        }
        return data
    }

    private func samples(_ pcm: Data) -> [Int16] {
        stride(from: 0, to: pcm.count, by: 2).map {
            Int16(bitPattern: UInt16(pcm[$0]) | UInt16(pcm[$0 + 1]) << 8)
        }
    }

    private func speech(amplitude: Double) -> [Float] {
        (0..<48_000).map { index -> Float in
            let time = Double(index) / 24_000
            let cycle = time.truncatingRemainder(dividingBy: 0.6)
            guard cycle > 0.09, cycle < 0.53 else { return 0 }
            let envelope = pow(sin(Double.pi * (cycle - 0.09) / 0.44), 2)
            let phase = 2 * Double.pi * (130 * time + 5 * sin(2 * Double.pi * 0.8 * time))
            let carrier = 0.7 * sin(phase) + 0.2 * sin(2 * phase) + 0.1 * sin(3 * phase)
            return Float(amplitude * envelope * carrier)
        }
    }
}
