import Foundation

/// One operation's bounded spoken answer. Terra continues generating while
/// one public sentence is synthesized; the second slot belongs to the final
/// answer. The caller owns a single output graph and drains it after finalize.
@MainActor
final class SpeechStreamCoordinator {
    typealias Synthesizer = @MainActor (String, String, @escaping @MainActor (Data) -> Void) async throws -> Data

    let operationID: UUID
    let voice: String
    private let synthesize: Synthesizer
    private let onPCM: @MainActor (Data, String) -> Void
    private let onUtteranceReady: (@MainActor (String) -> Void)?
    private let onFailure: (@MainActor (Error) -> Void)?
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var workerID = UUID()
    private var snapshots: [String: String] = [:]
    private var earlySource: String?
    private var earlyText: String?
    private var earlyPhase: AISpeechTextUpdate.Phase?
    private var reservedCharacters = 0
    private var finalized = false
    private var earlyInvalidated = false
    private var synthesisStarted = false
    private(set) var isCancelled = false
    private(set) var hasFailed = false
    /// Text whose first PCM has arrived, not a claim that playback finished.
    private(set) var spokenText = ""
    private(set) var spokenCharacterCount = 0
    private(set) var utteranceCount = 0

    init(operationID: UUID, voice: String, synthesize: @escaping Synthesizer,
         onPCM: @escaping @MainActor (Data, String) -> Void,
         onUtteranceReady: (@MainActor (String) -> Void)? = nil,
         onFailure: (@MainActor (Error) -> Void)? = nil) {
        self.operationID = operationID
        self.voice = DoppikoVoiceOption.normalizedID(voice)
        self.synthesize = synthesize
        self.onPCM = onPCM
        self.onUtteranceReady = onUtteranceReady
        self.onFailure = onFailure
    }

    func receive(_ update: AISpeechTextUpdate) {
        guard !isCancelled, !hasFailed, !finalized else { return }
        let source = update.requestID.uuidString + ":" + update.itemID
        if earlyText != nil, source != earlySource { return }
        let value = Self.speechText(update.text)
        if let previous = snapshots[source], !value.hasPrefix(previous), source == earlySource {
            // Already played public words cannot be retracted. Stop accepting
            // more PCM from this obsolete utterance and reserve the final slot.
            invalidateEarly()
        }
        if source == earlySource { earlyPhase = update.phase }
        if snapshots.count < 16 || snapshots[source] != nil { snapshots[source] = value }
        guard earlyText == nil, !earlyInvalidated,
              let sentence = Self.firstSentence(in: value) else { return }
        earlySource = source
        earlyText = sentence
        earlyPhase = update.phase
        snapshots = [source: value]
        enqueue(sentence)
    }

    /// Call once, only after the authoritative completed response and tool work.
    /// This drains synthesis; the owner then drains the shared audio player.
    func finalize(_ finalText: String) async {
        guard !isCancelled, !hasFailed else { return }
        if !finalized {
            finalized = true
            if !synthesisStarted, earlyText != nil {
                // The full reply won the race with the queued task. Nothing
                // was sent or paid for: render one final utterance instead.
                workerID = UUID()
                worker?.cancel()
                worker = nil
                queue.removeAll()
                reservedCharacters = 0
                utteranceCount = 0
                earlyText = nil
                earlySource = nil
            }
            let answer = Self.speechText(finalText)
            var remainder = answer
            if let earlyText, !earlyInvalidated {
                if answer.hasPrefix(earlyText) {
                    remainder = String(answer.dropFirst(earlyText.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                } else if earlyPhase != .commentary {
                    // A rewritten answer is authoritative. It may correct words
                    // already heard, but never replays the obsolete chunk.
                    invalidateEarly()
                }
            }
            let remaining = max(0, 320 - reservedCharacters)
            let final = Self.bounded(remainder, limit: remaining)
            if !final.isEmpty { enqueue(final) }
        }
        await withTaskCancellationHandler(operation: {
            while let current = worker { await current.value }
        }, onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.cancel() }
        })
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        workerID = UUID()
        queue.removeAll()
        worker?.cancel()
        worker = nil
    }

    private func invalidateEarly() {
        earlyInvalidated = true
        workerID = UUID()
        worker?.cancel()
        worker = nil
        queue.removeAll()
    }

    private func enqueue(_ text: String) {
        guard !isCancelled, !hasFailed, utteranceCount < 2 else { return }
        let value = Self.bounded(text, limit: 320 - reservedCharacters)
        guard !value.isEmpty else { return }
        utteranceCount += 1
        reservedCharacters += value.count
        queue.append(value)
        guard worker == nil else { return }
        let generation = UUID()
        workerID = generation
        worker = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.pump(generation)
        }
    }

    private func pump(_ generation: UUID) async {
        defer { if workerID == generation { worker = nil } }
        while workerID == generation, !isCancelled, !hasFailed, !queue.isEmpty, !Task.isCancelled {
            let text = queue.removeFirst()
            synthesisStarted = true
            var firstPCM = true
            do {
                _ = try await synthesize(text, voice) { [weak self] bytes in
                    guard let self, self.workerID == generation, !self.isCancelled, !self.hasFailed,
                          !Task.isCancelled, !bytes.isEmpty else { return }
                    if firstPCM {
                        firstPCM = false
                        if !self.spokenText.isEmpty { self.spokenText += " " }
                        self.spokenText += text
                        self.spokenCharacterCount += text.count
                        self.onUtteranceReady?(text)
                    }
                    self.onPCM(bytes, text)
                }
            } catch is CancellationError { return }
            catch {
                guard workerID == generation, !isCancelled else { return }
                // Ambiguous or partially played audio is never synthesized again.
                hasFailed = true
                queue.removeAll()
                onFailure?(error)
                return
            }
        }
    }

    /// Identical normalization is used for early speech and final-prefix removal.
    /// Readable labels survive; code blocks, URLs and citation markup do not.
    nonisolated static func speechText(_ raw: String) -> String {
        var result = String(raw.prefix(64_000))
        for (pattern, replacement) in [
            (#"(?s)```.*?(?:```|$)"#, " "),
            (#"\[([^\]]+)\]\([^)]*\)"#, "$1"),
            (#"https?://\S+"#, " "),
            (#"【[^】]*】|\[\d+(?:[,\s–-]+\d+)*\]"#, " "),
            (#"(?m)^\s{0,3}(?:#{1,6}\s+|[-*+]\s+|\d+[.)]\s+)"#, ""),
            (#"\*\*|__|`"#, ""),
            (#"\s+"#, " ")
        ] {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func firstSentence(in text: String) -> String? {
        var count = 0
        for index in text.indices {
            count += 1
            guard count <= 180 else { return nil }
            let character = text[index]
            guard ".!?。！？".contains(character) else { continue }
            let after = text.index(after: index)
            guard after == text.endIndex || text[after].isWhitespace else { continue }
            let sentence = String(text[...index])
            guard sentence.count >= 16, sentence.split(whereSeparator: { $0.isWhitespace }).count >= 2 else { continue }
            return sentence
        }
        return nil
    }

    nonisolated private static func bounded(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let prefix = String(text.prefix(limit))
        if let space = prefix.lastIndex(where: { $0.isWhitespace }), prefix.distance(from: prefix.startIndex, to: space) >= limit / 2 {
            return String(prefix[..<space]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
