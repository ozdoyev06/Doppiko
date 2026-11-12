import Foundation

/// Pure timing and matching rules. Nothing here opens a microphone, loads a
/// recognizer, writes a file, or sends a request.
struct WakeWordPolicy {
    enum Decision: Equatable { case none, quietCancel, submit, inputLimit }
    static let names = ["Doppiko", "Доппико"]
    static let sampleRate = 24_000
    static let maximumUploadBytes = 8_000_000
    static let maximumPCMBytes = maximumUploadBytes - 44

    let silenceDuration: TimeInterval
    let firstSpeechTimeout: TimeInterval
    private(set) var wakeTime: TimeInterval?
    private(set) var hasCommandSpeech = false
    private(set) var hasCommandWords = false
    private var freshSpeechAfter: TimeInterval = 0
    private var lastSpeechTime: TimeInterval = 0
    private var voicedDuration: TimeInterval = 0
    private var requiresWords = false
    private var finished = false
    private var noiseFloor = -62.0

    init(silenceDuration: TimeInterval = 1.1, firstSpeechTimeout: TimeInterval = 4) {
        self.silenceDuration = silenceDuration.isFinite ? max(0.5, silenceDuration) : 1.1
        self.firstSpeechTimeout = firstSpeechTimeout.isFinite ? max(1, firstSpeechTimeout) : 4
    }

    static func isWakeName(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .precomposedStringWithCanonicalMapping.lowercased()
        return names.contains { $0.lowercased() == trimmed }
    }

    /// A legacy command recognizer has no word timestamp. Its callback must
    /// be followed by new voice activity, excluding the trailing wake syllable.
    mutating func begin(wakeTime: TimeInterval, deliveredAt: TimeInterval,
                        requiresFreshSpeech: Bool, requiresWords: Bool) {
        self.wakeTime = wakeTime
        freshSpeechAfter = requiresFreshSpeech ? deliveredAt + 0.2 : wakeTime
        lastSpeechTime = deliveredAt
        voicedDuration = 0
        hasCommandSpeech = false
        hasCommandWords = false
        self.requiresWords = requiresWords
        finished = false
    }

    mutating func markCommandWords() { hasCommandWords = true }

    /// Prime voice activity from pre-roll without completing a command before
    /// the recognizer's accompanying word result has been processed.
    mutating func observeBufferedAudio(dbFS: Double, endingAt time: TimeInterval, duration: TimeInterval) {
        guard wakeTime != nil, time.isFinite, dbFS.isFinite, duration.isFinite, duration > 0 else { return }
        noteVoice(dbFS: dbFS, endingAt: time, duration: duration)
    }

    private mutating func noteVoice(dbFS: Double, endingAt time: TimeInterval, duration: TimeInterval) {
        let threshold = max(-44, min(-25, noiseFloor + 12))
        if time > freshSpeechAfter, dbFS > threshold {
            voicedDuration += min(duration, time - freshSpeechAfter)
            lastSpeechTime = time
            if voicedDuration >= 0.22 { hasCommandSpeech = true }
        } else if !hasCommandSpeech {
            voicedDuration = 0
        }
    }

    mutating func observe(dbFS: Double, endingAt time: TimeInterval, duration: TimeInterval,
                         pcmBytes: Int = 0) -> Decision {
        guard time.isFinite, duration.isFinite, duration > 0, dbFS.isFinite, !finished else { return .none }
        guard let wakeTime else {
            noiseFloor = noiseFloor * 0.985 + max(-90, min(-25, dbFS)) * 0.015
            return .none
        }
        if pcmBytes > Self.maximumPCMBytes { finished = true; return .inputLimit }
        noteVoice(dbFS: dbFS, endingAt: time, duration: duration)
        if hasCommandSpeech, time - lastSpeechTime >= silenceDuration {
            finished = true
            return !requiresWords || hasCommandWords ? .submit : .quietCancel
        }
        if !hasCommandSpeech, time - max(wakeTime, freshSpeechAfter) >= firstSpeechTimeout {
            finished = true
            return .quietCancel
        }
        return .none
    }

    static func wav(pcm: Data) -> Data {
        var data = Data("RIFF".utf8)
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        u32(UInt32(pcm.count + 36)); data.append(Data("WAVEfmt ".utf8)); u32(16)
        u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(UInt32(pcm.count)); data.append(pcm)
        return data
    }
}

struct WakeAudioChunk {
    let pcm: Data
    let dbFS: Double
    var duration: TimeInterval { Double(pcm.count) / Double(WakeWordPolicy.sampleRate * 2) }
}

/// Small bounded pre-roll, preserving command audio that arrived before a
/// recognition callback. The wake listener trims by the available timestamps.
struct WakeAudioRing {
    let duration: TimeInterval
    private(set) var endTime: TimeInterval = 0
    private var entries: [(start: TimeInterval, chunk: WakeAudioChunk)] = []
    init(duration: TimeInterval = 4) { self.duration = duration }
    mutating func append(_ chunk: WakeAudioChunk) {
        guard !chunk.pcm.isEmpty else { return }
        entries.append((endTime, chunk)); endTime += chunk.duration
        let oldest = endTime - duration
        entries.removeAll { $0.start + $0.chunk.duration <= oldest }
    }
    func pcm(since time: TimeInterval) -> Data {
        var result = Data()
        for entry in entries {
            let end = entry.start + entry.chunk.duration
            guard end > time else { continue }
            let skip = max(0, min(entry.chunk.pcm.count, Int(max(0, time - entry.start) * Double(WakeWordPolicy.sampleRate)) * 2))
            result.append(entry.chunk.pcm.dropFirst(skip))
        }
        return result
    }
    func chunks(since time: TimeInterval) -> [(endingAt: TimeInterval, chunk: WakeAudioChunk)] {
        entries.compactMap { entry in
            let end = entry.start + entry.chunk.duration
            guard end > time else { return nil }
            let skip = max(0, min(entry.chunk.pcm.count, Int(max(0, time - entry.start) * Double(WakeWordPolicy.sampleRate)) * 2))
            return (end, WakeAudioChunk(pcm: Data(entry.chunk.pcm.dropFirst(skip)), dbFS: entry.chunk.dbFS))
        }
    }
}
