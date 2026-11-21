import Foundation
import CryptoKit
import CoreFoundation

enum SpeechTransport: String, Equatable, Sendable {
    case speechAPI, realtime
}

/// The cache and request share one immutable vocal contract. Input wording or
/// language never selects another voice, delivery style or speaking speed.
struct StableSpeechContract: Equatable, Sendable {
    static let version = 3
    static let instructions = "Read the input verbatim in its original language. Use the selected voice with warm, engaged conversational intonation, clear pronunciation and an even pace, as one continuous explanation. Use a clean solo speaking voice, without music, ambience, sound effects or added vocalizations. Do not add, omit, translate or paraphrase words, act out characters, or read these instructions aloud."
    let model: String
    let voice: String
    let speed = 1.0

    init(model: String, voice: String) {
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.voice = DoppikoVoiceOption.normalizedID(voice)
    }

    func cacheKey(for text: String) -> String {
        // Length prefixes make arbitrary text and separators unambiguous.
        let fields = ["stable-speech", String(Self.version), model, voice,
                      Self.instructions, String(speed), "pcm-s16le-24000-mono", text]
        let material = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func payload(for text: String) -> [String: Any] {
        ["model": model, "input": text, "voice": voice, "instructions": Self.instructions,
         "speed": speed, "response_format": "pcm", "stream_format": "sse"]
    }

    func reservation(for text: String) -> Double {
        let outputBound = OpenAIClient.speechOutputTokenLimit(for: text)
        let inputBound = text.utf8.count + Self.instructions.utf8.count + 1024
        return (Double(outputBound) * 12 + Double(inputBound) * 0.60) / 1_000_000
    }
}

/// SSE framing is separate from UTF-8 byte framing. Only complete, aligned
/// samples leave consume; finish requires an explicit successful terminal event.
struct SpeechAudioStreamAccumulator {
    static let maximumPCMBytes = 1_800_000
    private var dataLines: [String] = []
    private var eventName = ""
    private var eventBytes = 0
    private var pcm = Data()
    private var publishedBytes = 0
    private var failed = false
    private(set) var isComplete = false
    private(set) var cost: Double?

    mutating func consume(line incoming: String) throws -> Data? {
        guard !failed else { throw OpenAIError.invalidResponse }
        do {
            let line = incoming.hasSuffix("\r") ? String(incoming.dropLast()) : incoming
            if line.isEmpty { return try flushFrame() }
            if line.hasPrefix(":") { return nil }
            if line.hasPrefix("event:") {
                eventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                guard eventName.utf8.count <= 128 else { throw OpenAIError.inputLimit }
            } else if line.hasPrefix("data:") {
                let value = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                eventBytes += value.utf8.count + 1
                guard eventBytes <= 2_000_000 else { throw OpenAIError.inputLimit }
                dataLines.append(value)
            }
            return nil
        } catch { failed = true; throw error }
    }

    mutating func finish() throws -> (pcm: Data, cost: Double?) {
        guard !failed else { throw OpenAIError.invalidResponse }
        do {
            _ = try flushFrame()
            guard isComplete, !pcm.isEmpty, pcm.count.isMultiple(of: 2) else {
                throw OpenAIError.voiceUnavailable
            }
            return (pcm, cost)
        } catch { failed = true; throw error }
    }

    private mutating func flushFrame() throws -> Data? {
        let header = eventName
        let payload = dataLines.joined(separator: "\n")
        eventName = ""; dataLines.removeAll(keepingCapacity: true); eventBytes = 0
        guard !payload.isEmpty else {
            if header == "error" { throw OpenAIError.voiceUnavailable }
            return nil
        }
        guard payload != "[DONE]" else { return nil }
        guard let bytes = payload.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw OpenAIError.invalidResponse
        }
        let type = object["type"] as? String ?? header
        guard header != "error", type != "error", object["error"] == nil else {
            throw OpenAIError.voiceUnavailable
        }
        switch type {
        case "speech.audio.delta":
            guard !isComplete, let audio = object["audio"] as? String,
                  let chunk = Data(base64Encoded: audio),
                  chunk.count <= Self.maximumPCMBytes - pcm.count else {
                throw OpenAIError.voiceUnavailable
            }
            pcm.append(chunk)
            let aligned = pcm.count - pcm.count % 2
            guard aligned > publishedBytes else { return nil }
            let ready = Data(pcm[publishedBytes..<aligned])
            publishedBytes = aligned
            return ready
        case "speech.audio.done":
            guard !isComplete else { throw OpenAIError.invalidResponse }
            if let usageValue = object["usage"] {
                guard let usage = usageValue as? [String: Any] else { throw OpenAIError.invalidResponse }
                func count(_ key: String) throws -> Double? {
                    guard let raw = usage[key] else { return nil }
                    guard let number = raw as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID() else { throw OpenAIError.invalidResponse }
                    let value = number.doubleValue
                    guard value.isFinite, value >= 0, value.rounded(.towardZero) == value else { throw OpenAIError.invalidResponse }
                    return value
                }
                let input = try count("input_tokens"), output = try count("output_tokens")
                _ = try count("total_tokens")
                if let input, let output, output > 0 {
                    let reported = (input * 0.60 + output * 12) / 1_000_000
                    guard reported.isFinite else { throw OpenAIError.invalidResponse }
                    cost = reported
                }
            }
            isComplete = true
            return nil
        default:
            // Future metadata events do not create audio or prove completion.
            return nil
        }
    }
}
