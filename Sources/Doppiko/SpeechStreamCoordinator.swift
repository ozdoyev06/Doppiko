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
    private var finalized = false
    private var completedCommentaryItems = Set<String>()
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
            var remaining = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            for previous in commentary where remaining.hasPrefix(previous) {
                remaining = String(remaining.dropFirst(previous.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let final = SpokenReplyPolicy.text(remaining)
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

    var isSynthesizing: Bool { worker != nil }
    private var commentary: [String] = []
    func recordPresented(_ phrases: [String]) { commentary.append(contentsOf: phrases) }
    func narrate(_ update: AISpeechTextUpdate, completeCue: Bool = false) {
        guard update.phase == .commentary, update.isItemComplete, !finalized, queue.count < 2,
              completedCommentaryItems.insert(update.itemID).inserted else { return }
        let phrase = completeCue ? SpokenReplyPolicy.pointCue(update.text) : SpokenReplyPolicy.text(update.text)
        let normalized = Self.normalized(phrase)
        guard !phrase.isEmpty, !commentary.contains(where: { Self.normalized($0) == normalized }) else { return }
        commentary.append(phrase)
        enqueue(phrase)
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    private func enqueue(_ text: String) {
        guard !isCancelled, !hasFailed,
              !text.isEmpty, text.count <= SpokenReplyPolicy.maximumCharacters else { return }
        utteranceCount += 1
        queue.append(text)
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
        SpokenReplyPolicy.cleanedText(raw)
    }
}
