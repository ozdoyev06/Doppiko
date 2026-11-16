import Foundation

/// One operation's bounded spoken answer, rendered by one synthesis request.
/// Public text previews remain silent; the accepted final text streams PCM
/// through the caller's single output graph, without restarting the voice.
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
    private var reservedCharacters = 0
    private var finalized = false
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

    /// Kept for the public streaming-text integration. Partial text, including
    /// rewritten previews and tool progress, must not start a separate voice.
    func receive(_ update: AISpeechTextUpdate) {
        guard !isCancelled, !hasFailed, !finalized else { return }
    }

    /// Accept the final answer once and stream its one synthesis to completion.
    /// Repeated/concurrent calls drain the same worker without another request.
    func finalize(_ finalText: String) async {
        guard !Task.isCancelled else { cancel(); return }
        guard !isCancelled, !hasFailed else { return }
        if !finalized {
            finalized = true
            let final = Self.bounded(Self.speechText(finalText), limit: 320)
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

    private func enqueue(_ text: String) {
        guard !isCancelled, !hasFailed, utteranceCount < 1 else { return }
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
