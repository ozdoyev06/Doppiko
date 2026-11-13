import Foundation

/// Pure timing and matching rules. Nothing here opens a microphone, loads a
/// recognizer, writes a file, or sends a request.
struct WakeWordPolicy {
    enum Decision: Equatable { case none, quietCancel, submit, inputLimit }
    static let names = ["Doppiko", "Доппико"]
    static let sampleRate = 24_000
    static let maximumUploadBytes = 8_000_000
    static let maximumPCMBytes = maximumUploadBytes - 44
    static let maximumLocalInferenceDuration: TimeInterval = 12
    static let localWordConfirmationGrace = maximumLocalInferenceDuration + 0.5
    static let preRollDuration = maximumLocalInferenceDuration + 4

    let silenceDuration: TimeInterval
    let firstSpeechTimeout: TimeInterval
    private(set) var wakeTime: TimeInterval?
    private(set) var hasCommandSpeech = false
    private(set) var hasCommandWords = false
    private var freshSpeechAfter: TimeInterval = 0
    private var firstSpeechDeadline: TimeInterval = 0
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

    /// Overlapping decoder windows may still contain the wake name or words
    /// spoken before it. Only a separate word beginning at the name boundary
    /// can confirm a command; a later segment end alone is insufficient.
    static func wordsFollowWake(lastWordStart: TimeInterval?, speechEnd: TimeInterval?,
                                wakeEnd: TimeInterval) -> Bool {
        guard let start = lastWordStart, let end = speechEnd,
              start.isFinite, end.isFinite, wakeEnd.isFinite else { return false }
        return start >= wakeEnd - 0.02 && end > max(start, wakeEnd + 0.1)
    }

    /// A legacy command recognizer has no word timestamp. Its callback must
    /// be followed by new voice activity, excluding the trailing wake syllable.
    mutating func begin(wakeTime: TimeInterval, deliveredAt: TimeInterval,
                        requiresFreshSpeech: Bool, requiresWords: Bool) {
        self.wakeTime = wakeTime
        freshSpeechAfter = requiresFreshSpeech ? deliveredAt + 0.2 : wakeTime
        // Recognition can finish seconds after the acoustic name. Give the
        // person the full response interval after the listening cue arrives.
        firstSpeechDeadline = max(wakeTime, deliveredAt, freshSpeechAfter) + firstSpeechTimeout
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
                         pcmBytes: Int = 0, awaitingCommandWords: Bool = false) -> Decision {
        guard time.isFinite, duration.isFinite, duration > 0, dbFS.isFinite, !finished else { return .none }
        guard wakeTime != nil else {
            noiseFloor = noiseFloor * 0.985 + max(-90, min(-25, dbFS)) * 0.015
            return .none
        }
        if pcmBytes > Self.maximumPCMBytes { finished = true; return .inputLimit }
        noteVoice(dbFS: dbFS, endingAt: time, duration: duration)
        if hasCommandSpeech, time - lastSpeechTime >= silenceDuration {
            // A quiet tail schedules local decoding before this pause expires.
            // Do not discard original command audio while that bounded request
            // is still returning. This never authorizes an upload by itself.
            if requiresWords, !hasCommandWords, awaitingCommandWords,
               time - lastSpeechTime < Self.localWordConfirmationGrace { return .none }
            finished = true
            return !requiresWords || hasCommandWords ? .submit : .quietCancel
        }
        if !hasCommandSpeech, time >= firstSpeechDeadline {
            finished = true
            return .quietCancel
        }
        // Continuous room noise must not keep a name-only interaction open
        // indefinitely. The pending decoder receives one bounded grace period
        // to establish a real word, even if VAD keeps seeing acoustic energy.
        if requiresWords, !hasCommandWords, time >= firstSpeechDeadline,
           !awaitingCommandWords || time >= firstSpeechDeadline + Self.localWordConfirmationGrace {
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
    private(set) var endSample: Int64 = 0
    var endTime: TimeInterval { Double(endSample) / Double(WakeWordPolicy.sampleRate) }
    var startTime: TimeInterval {
        Double(entries.first?.startSample ?? endSample) / Double(WakeWordPolicy.sampleRate)
    }
    private var entries: [(startSample: Int64, chunk: WakeAudioChunk)] = []
    init(duration: TimeInterval = 4) {
        self.duration = duration.isFinite ? max(0, duration) : 4
    }
    mutating func append(_ chunk: WakeAudioChunk) {
        guard !chunk.pcm.isEmpty, chunk.pcm.count.isMultiple(of: 2) else { return }
        entries.append((endSample, chunk)); endSample += Int64(chunk.pcm.count / 2)
        let oldest = endTime - duration
        entries.removeAll {
            Double($0.startSample + Int64($0.chunk.pcm.count / 2)) / Double(WakeWordPolicy.sampleRate) <= oldest
        }
    }
    func containsAudio(since time: TimeInterval) -> Bool {
        time.isFinite && time >= startTime && time <= endTime
    }
    func pcm(since time: TimeInterval) -> Data {
        guard let firstSample = sample(at: time) else { return Data() }
        var result = Data()
        for entry in entries {
            let end = entry.startSample + Int64(entry.chunk.pcm.count / 2)
            guard end > firstSample else { continue }
            let skip = Int(max(0, min(Int64(entry.chunk.pcm.count / 2), firstSample - entry.startSample))) * 2
            result.append(entry.chunk.pcm.dropFirst(skip))
        }
        return result
    }
    func chunks(since time: TimeInterval) -> [(endingAt: TimeInterval, chunk: WakeAudioChunk)] {
        guard let firstSample = sample(at: time) else { return [] }
        return entries.compactMap { entry in
            let end = entry.startSample + Int64(entry.chunk.pcm.count / 2)
            guard end > firstSample else { return nil }
            let skip = Int(max(0, min(Int64(entry.chunk.pcm.count / 2), firstSample - entry.startSample))) * 2
            return (Double(end) / Double(WakeWordPolicy.sampleRate),
                    WakeAudioChunk(pcm: Data(entry.chunk.pcm.dropFirst(skip)), dbFS: entry.chunk.dbFS))
        }
    }

    private func sample(at time: TimeInterval) -> Int64? {
        guard time.isFinite else { return nil }
        if time <= 0 { return 0 }
        if time >= endTime { return endSample }
        // Decoder timestamps already identify a sample. Round to that nearest
        // sample so division/multiplication cannot pull its index one earlier.
        return Int64((time * Double(WakeWordPolicy.sampleRate)).rounded())
    }
}
