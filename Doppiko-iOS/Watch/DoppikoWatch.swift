import SwiftUI
import WatchKit
import WatchConnectivity
import AVFoundation

enum WatchPrefs {
    static let volumeKey = "watch.voice.volume"
    static let wordsKey = "watch.voice.words"
    static let intervalKey = "watch.voice.interval"
    static let voiceKey = "watch.voice.voice"
    static let autoKey = "watch.voice.auto"
    static let defaultVolume = 0.04
    static let defaultWords = 2
    static let defaultInterval = 5.0
    static let defaultVoice = "marin"
}

struct WatchVoiceSettings {
    let volume: Double
    let words: Int
    let interval: Double
    let voice: String
    let autoSpeak: Bool

    static func load(_ defaults: UserDefaults = .standard) -> WatchVoiceSettings {
        let volume = defaults.object(forKey: WatchPrefs.volumeKey) as? Double ?? WatchPrefs.defaultVolume
        let words = defaults.object(forKey: WatchPrefs.wordsKey) as? Int ?? WatchPrefs.defaultWords
        let interval = defaults.object(forKey: WatchPrefs.intervalKey) as? Double ?? WatchPrefs.defaultInterval
        let voice = defaults.string(forKey: WatchPrefs.voiceKey) ?? WatchPrefs.defaultVoice
        let auto = defaults.object(forKey: WatchPrefs.autoKey) as? Bool ?? true
        return WatchVoiceSettings(volume: min(max(volume, 0), 1),
                                  words: min(max(words, 1), 6),
                                  interval: min(max(interval, 0.5), 30),
                                  voice: voice,
                                  autoSpeak: auto)
    }
}

/// Pure black and muted greys keep the Watch display as dim as watchOS allows
/// a third-party app to be while the answer text stays readable.
private enum WatchTheme {
    static let background = Color.black
    static let card = Color(white: 0.055)
    static let text = Color(white: 0.68)
    static let control = Color(white: 0.58)
    static let controlDim = Color(white: 0.38)
    static let controlFill = Color(white: 0.075)
    static let faint = Color(white: 0.34)
    static let accent = Color(red: 0.47, green: 0.36, blue: 0.62)
    static let record = Color(red: 0.58, green: 0.22, blue: 0.22)
    static let recordText = Color(red: 0.78, green: 0.45, blue: 0.45)
    static let warning = Color(red: 0.66, green: 0.48, blue: 0.22)
    static let mint = Color(red: 0.38, green: 0.58, blue: 0.52)
}

private struct WatchVoiceOption: Identifiable {
    let id: String
    let title: String
}

private let watchVoiceOptions: [WatchVoiceOption] = [
    .init(id: "marin", title: "Marin"),
    .init(id: "cedar", title: "Cedar"),
    .init(id: "coral", title: "Coral"),
    .init(id: "ash", title: "Ash"),
    .init(id: "alloy", title: "Alloy"),
    .init(id: "sage", title: "Sage"),
    .init(id: "shimmer", title: "Shimmer"),
    .init(id: "verse", title: "Verse"),
    .init(id: "ballad", title: "Ballad"),
    .init(id: "echo", title: "Echo")
]

@main struct DoppikoWatch: App {
    var body: some Scene { WindowGroup { WatchChat() } }
}

@MainActor final class Relay: NSObject, ObservableObject, WCSessionDelegate, AVAudioRecorderDelegate {
    @Published var status = ""
    @Published var busy = false
    @Published var stage = ""
    @Published var recording = false
    @Published var answer = ""
    @Published var preview: UIImage?
    @Published var speaking = false
    @Published var speechNote = ""
    @Published var speechError: String?

    var recorder: AVAudioRecorder?
    var photoID = ""
    var model = ChatModel.terra

    private var recordStartedAt: Date?
    private var cancelRecording = false
    private var speechToken = UUID()
    private var speechTask: Task<Void, Never>?
    private var prefetchTask: Task<Data, Error>?
    private var player: AVAudioPlayer?
    private var pendingSpeech: [String: CheckedContinuation<Data, Error>] = [:]

    override init() {
        super.init()
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}

    private func haptic(_ type: WKHapticType) {
        WKInterfaceDevice.current().play(type)
    }

    // MARK: - Chat and camera

    func send(_ action: String, text: String? = nil, audio: Data? = nil) {
        guard !busy else { return }
        guard WCSession.default.isReachable else {
            status = "Откройте Doppiko на iPhone"
            haptic(.failure)
            return
        }
        stopSpeech()
        busy = true
        speechError = nil
        if action == "ask" {
            status = "Обработка…"
            answer = ""
            speechNote = ""
            haptic(.click)
        } else {
            status = ""
        }
        var body: [String: Any] = ["action": action, "model": model.rawValue, "photo": stage == "photo"]
        body["id"] = photoID
        body["text"] = text
        body["audio"] = audio
        WCSession.default.sendMessage(body) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.busy = false
                if let error = result["error"] as? String {
                    self.status = error
                    self.haptic(.failure)
                    if action == "snap" { self.stage = "" }
                } else if let value = result["stage"] as? String {
                    self.stage = value
                    self.photoID = result["id"] as? String ?? ""
                    self.preview = (result["thumb"] as? Data).flatMap { UIImage(data: $0) }
                    self.haptic(.click)
                } else if let answer = result["answer"] as? String {
                    self.answer = answer
                    self.stage = ""
                    self.status = ""
                    self.haptic(.success)
                    self.autoSpeakIfNeeded()
                }
            }
        } errorHandler: { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.busy = false
                self.status = "Связь прервалась. Проверьте чат на iPhone"
                self.haptic(.failure)
            }
        }
    }

    // MARK: - Microphone

    /// Single tap toggles recording. An accidental double tap cancels the
    /// too-short clip instead of sending silence. Hardware Double Tap maps to
    /// this same primary button on supported watches.
    func mic() {
        if recording {
            if let started = recordStartedAt, Date().timeIntervalSince(started) < 0.7 {
                cancelRecording = true
            }
            recorder?.stop()
            return
        }
        guard !busy else { return }
        stopSpeech()
        speechError = nil
        haptic(.click)
        let session = AVAudioSession.sharedInstance()
        busy = true
        session.requestRecordPermission { [weak self] allowed in
            Task { @MainActor in
                guard let self else { return }
                self.busy = false
                guard allowed else {
                    self.status = "Разрешите микрофон"
                    self.haptic(.failure)
                    return
                }
                do {
                    try session.setCategory(.record)
                    try session.setActive(true)
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("speech.m4a")
                    try? FileManager.default.removeItem(at: url)
                    let record = try AVAudioRecorder(url: url, settings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000,
                        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 20000])
                    record.delegate = self
                    self.recorder = record
                    self.recordStartedAt = Date()
                    self.cancelRecording = false
                    self.recording = record.record(forDuration: 18)
                    self.status = self.recording ? "Говорите · до 18 с" : "Микрофон занят"
                    if self.recording { self.haptic(.start) }
                } catch {
                    self.status = error.localizedDescription
                    self.haptic(.failure)
                }
            }
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let url = recorder.url
        Task { @MainActor in
            recording = false
            self.recorder = nil
            let started = recordStartedAt
            let cancelled = cancelRecording
            recordStartedAt = nil
            cancelRecording = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            defer { try? FileManager.default.removeItem(at: url) }
            guard !cancelled else { status = ""; haptic(.click); return }
            guard flag, let data = try? Data(contentsOf: url), data.count > 1024,
                  let started, Date().timeIntervalSince(started) >= 0.6 else {
                status = "Слишком коротко"
                haptic(.failure)
                return
            }
            guard data.count < 60_000 else {
                status = "Повторите короче"
                haptic(.failure)
                return
            }
            haptic(.stop)
            send("ask", audio: data)
        }
    }

    // MARK: - Quiet OpenAI speech

    private static let speechInstructions = "Read the input verbatim in its original language, quietly and evenly. Read only the supplied text."

    func autoSpeakIfNeeded() {
        let settings = WatchVoiceSettings.load()
        guard settings.autoSpeak, !answer.isEmpty else { return }
        speak(answer)
    }

    func speakAnswer() {
        guard !answer.isEmpty else { return }
        speak(answer)
    }

    func speak(_ text: String) {
        stopSpeech()
        let settings = WatchVoiceSettings.load()
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return }
        let token = UUID()
        speechToken = token
        speaking = true
        speechError = nil
        speechNote = "Озвучка…"
        speechTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                try AVAudioSession.sharedInstance().setActive(true)
                var index = 0
                var prefetched: (index: Int, data: Data)?
                while index < tokens.count {
                    try Task.checkCancellation()
                    guard self.speechToken == token else { return }
                    let end = self.chunkEnd(tokens, from: index, words: settings.words)
                    let chunk = tokens[index..<end].joined(separator: " ")
                    let started = ContinuousClock.now
                    let audio: Data
                    if let ready = prefetched, ready.index == index {
                        audio = ready.data
                        prefetched = nil
                    } else {
                        audio = try await self.fetchSpeech(chunk, voice: settings.voice)
                    }
                    try Task.checkCancellation()
                    guard self.speechToken == token else { return }
                    self.speechNote = "Озвучка \(index + 1)–\(end) из \(tokens.count)"
                    if end < tokens.count {
                        let nextEnd = self.chunkEnd(tokens, from: end, words: settings.words)
                        let nextChunk = tokens[end..<nextEnd].joined(separator: " ")
                        self.prefetchTask?.cancel()
                        self.prefetchTask = Task { try await self.fetchSpeech(nextChunk, voice: settings.voice) }
                    }
                    try await self.play(audio, volume: settings.volume)
                    index = end
                    guard index < tokens.count else { break }
                    let elapsed = started.duration(to: .now)
                    let interval = Duration.seconds(settings.interval)
                    if elapsed < interval {
                        try await Task.sleep(for: interval - elapsed)
                    }
                    guard self.speechToken == token else { return }
                    if let task = self.prefetchTask {
                        self.prefetchTask = nil
                        prefetched = (index, try await task.value)
                    }
                }
            } catch is CancellationError {
                // A new answer or recording cancelled this speech pass.
            } catch {
                if self.speechToken == token {
                    self.speechError = (error as? LocalizedError)?.errorDescription ?? "Озвучка OpenAI недоступна"
                    self.haptic(.failure)
                }
            }
            if self.speechToken == token { self.finishSpeech() }
        }
    }

    func stopSpeech() {
        let wasActive = speaking || speechTask != nil || player != nil
        speechToken = UUID()
        speechTask?.cancel()
        speechTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        player?.stop()
        player = nil
        speaking = false
        speechNote = ""
        if wasActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func finishSpeech() {
        speechTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        player?.stop()
        player = nil
        speaking = false
        speechNote = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Keeps each TTS request short (words + characters) so its MP3 reply fits
    /// into a single WatchConnectivity message.
    private func chunkEnd(_ tokens: [String], from start: Int, words: Int) -> Int {
        guard start < tokens.count else { return start }
        let limit = min(max(words, 1), 6)
        var end = start
        var characters = 0
        while end < tokens.count && end - start < limit {
            let addition = tokens[end].count + (end > start ? 1 : 0)
            if end > start && characters + addition > 90 { break }
            characters += addition
            end += 1
        }
        return max(end, start + 1)
    }

    private func play(_ data: Data, volume: Double) async throws {
        let audio = try AVAudioPlayer(data: data)
        audio.volume = Float(min(max(volume, 0), 1))
        audio.prepareToPlay()
        player = audio
        defer {
            audio.stop()
            if player === audio { player = nil }
        }
        guard audio.play() else { throw SpeechFailure.message("Не удалось воспроизвести озвучку") }
        while audio.isPlaying {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func fetchSpeech(_ text: String, voice: String) async throws -> Data {
        guard WCSession.default.isReachable else {
            throw SpeechFailure.message("Откройте Doppiko на iPhone")
        }
        let id = UUID().uuidString
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self,
                  let continuation = self.pendingSpeech.removeValue(forKey: id) else { return }
            continuation.resume(throwing: SpeechFailure.message("OpenAI не ответил"))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            pendingSpeech[id] = continuation
            WCSession.default.sendMessage(["action": "speak", "id": id, "text": text, "voice": voice], replyHandler: { [weak self] reply in
                Task { @MainActor in
                    guard let self, let continuation = self.pendingSpeech.removeValue(forKey: id) else { return }
                    if let audio = reply["audio"] as? Data, !audio.isEmpty {
                        continuation.resume(returning: audio)
                    } else {
                        continuation.resume(throwing: SpeechFailure.message(reply["error"] as? String ?? "Нет аудио"))
                    }
                }
            }, errorHandler: { [weak self] error in
                Task { @MainActor in
                    guard let self, let continuation = self.pendingSpeech.removeValue(forKey: id) else { return }
                    continuation.resume(throwing: SpeechFailure.message(error.localizedDescription))
                }
            })
        }
    }

    private enum SpeechFailure: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }
}

extension View {
    /// Apple Watch Double Tap (watchOS 11 SDK) runs the microphone button.
    /// Older SDKs/watches simply use the on-screen tap.
    @ViewBuilder func watchPrimaryAction() -> some View {
        #if compiler(>=6.0)
        if #available(watchOS 11.0, *) {
            self.handGestureShortcut(.primaryAction)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

struct WatchChat: View {
    @StateObject private var link = Relay()
    @AppStorage("chat.model") private var model = ChatModel.terra
    @State private var text = ""
    @State private var showSettings = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            WatchTheme.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 10) {
                    header
                    recordControl
                    if !link.status.isEmpty {
                        Text(link.status).font(.caption2).foregroundStyle(WatchTheme.warning).multilineTextAlignment(.center)
                    }
                    if let error = link.speechError {
                        Text(error).font(.caption2).foregroundStyle(WatchTheme.warning).multilineTextAlignment(.center)
                    }
                    if link.busy { ProgressView().tint(WatchTheme.controlDim).scaleEffect(0.8) }
                    cameraRow
                    if link.stage == "photo" { photoRow }
                    textComposer
                    if !link.answer.isEmpty { answerSection }
                }
                .padding(.horizontal, 2)
                .padding(.bottom, 12)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) { WatchSettingsView() }
        .onAppear { link.model = model }
        .onChange(of: model) { link.model = $0 }
        .onChange(of: link.answer) { _ in text = "" }
        .onChange(of: scenePhase) { phase in
            if phase != .active { link.stopSpeech() }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            ModelMenu()
                .disabled(link.busy || link.recording)
                .tint(WatchTheme.accent)
            Spacer(minLength: 0)
            Button {
                link.stopSpeech()
                showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3").font(.footnote)
            }
            .buttonStyle(.plain)
            .foregroundStyle(WatchTheme.control)
            .accessibilityLabel("Настройки")
        }
    }

    private var recordControl: some View {
        VStack(spacing: 5) {
            Button { link.mic() } label: {
                ZStack {
                    Circle().fill(link.recording ? WatchTheme.record.opacity(0.35) : WatchTheme.controlFill)
                    Circle().strokeBorder(link.recording ? WatchTheme.record : WatchTheme.control, lineWidth: 1.5)
                    Image(systemName: link.recording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(link.recording ? WatchTheme.recordText : WatchTheme.control)
                }
                .frame(width: 70, height: 70)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(link.busy && !link.recording)
            .watchPrimaryAction()
            .accessibilityLabel(link.recording ? "Остановить и отправить" : "Записать голос")
            Text(link.recording ? "Тап — отправить" : "Тап или Double Tap — запись")
                .font(.system(size: 10))
                .foregroundStyle(WatchTheme.faint)
                .multilineTextAlignment(.center)
        }
    }

    private var cameraRow: some View {
        HStack(spacing: 12) {
            Button { link.send(link.stage == "camera" ? "snap" : "camera") } label: {
                Label(link.stage == "camera" ? "Снять" : "Камера",
                      systemImage: link.stage == "camera" ? "camera.circle.fill" : "camera")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(link.stage == "camera" ? WatchTheme.mint : WatchTheme.controlDim)
            .disabled(link.recording || link.busy)
            .accessibilityLabel(link.stage == "camera" ? "Снять" : "Камера iPhone")
        }
    }

    private var photoRow: some View {
        VStack(spacing: 4) {
            if let thumb = link.preview {
                Image(uiImage: thumb).resizable().scaledToFit().frame(maxHeight: 86).cornerRadius(10).opacity(0.8)
            }
            Button("Убрать из запроса") { link.stage = ""; link.preview = nil }
                .font(.system(size: 10))
                .buttonStyle(.plain)
                .foregroundStyle(WatchTheme.controlDim)
                .disabled(link.busy || link.recording)
            Label("Фото в чате", systemImage: "photo")
                .font(.system(size: 10))
                .foregroundStyle(WatchTheme.mint)
        }
    }

    private var textComposer: some View {
        VStack(spacing: 5) {
            TextField("Вопрос", text: $text)
                .font(.footnote)
                .foregroundStyle(WatchTheme.text)
                .tint(WatchTheme.accent)
                .disabled(link.recording || link.busy)
            if !text.isEmpty || link.stage == "photo" {
                Button(text.isEmpty ? "Описать фото" : "Отправить") {
                    link.send("ask", text: text.isEmpty ? "Опиши это фото" : text)
                }
                .font(.caption2)
                .buttonStyle(.plain)
                .foregroundStyle(WatchTheme.control)
                .disabled(link.recording || link.busy)
            }
        }
    }

    private var answerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Button {
                    if link.speaking { link.stopSpeech() } else { link.speakAnswer() }
                } label: {
                    Label(link.speaking ? "Стоп" : "Слушать",
                          systemImage: link.speaking ? "stop.fill" : "speaker.wave.1")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(WatchTheme.control)
                .disabled(link.recording || link.busy)
                if !link.speechNote.isEmpty {
                    Text(link.speechNote)
                        .font(.system(size: 9))
                        .foregroundStyle(WatchTheme.faint)
                        .lineLimit(1)
                }
            }
            Text(link.answer)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(WatchTheme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .background(WatchTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct WatchSettingsView: View {
    @AppStorage(WatchPrefs.volumeKey) private var volume = WatchPrefs.defaultVolume
    @AppStorage(WatchPrefs.wordsKey) private var words = WatchPrefs.defaultWords
    @AppStorage(WatchPrefs.intervalKey) private var interval = WatchPrefs.defaultInterval
    @AppStorage(WatchPrefs.voiceKey) private var voice = WatchPrefs.defaultVoice
    @AppStorage(WatchPrefs.autoKey) private var autoSpeak = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Настройки")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WatchTheme.text)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WatchTheme.control)
                    .accessibilityLabel("Закрыть")
                }
                Toggle(isOn: $autoSpeak) {
                    Text("Озвучивать ответ").font(.system(size: 11))
                }
                .tint(WatchTheme.accent)

                setting(title: "Громкость", value: "\(Int((volume * 100).rounded())) %") {
                    Slider(value: $volume, in: 0...0.3, step: 0.01).tint(WatchTheme.accent)
                }
                setting(title: "Слов за раз", value: "\(words)") {
                    Slider(value: Binding(get: { Double(words) }, set: { words = Int($0.rounded()) }),
                           in: 1...6, step: 1)
                        .tint(WatchTheme.accent)
                }
                setting(title: "Пауза", value: String(format: "%.1f с", interval)) {
                    Slider(value: $interval, in: 1...15, step: 0.5).tint(WatchTheme.accent)
                }
                Picker("Голос", selection: $voice) {
                    ForEach(watchVoiceOptions) { option in
                        Text(option.title).tag(option.id)
                    }
                }
                .font(.system(size: 11))
                .tint(WatchTheme.accent)

                Text("По умолчанию: 2 слова раз в 5 секунд, громкость 4 %. Озвучка синтезируется OpenAI на iPhone.")
                    .font(.system(size: 10))
                    .foregroundStyle(WatchTheme.faint)
            }
            .padding(.horizontal, 4)
        }
        .background(WatchTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func setting<Content: View>(title: String, value: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.system(size: 11)).foregroundStyle(WatchTheme.text)
                Spacer()
                Text(value).font(.system(size: 11)).foregroundStyle(WatchTheme.control)
            }
            content()
        }
    }
}
