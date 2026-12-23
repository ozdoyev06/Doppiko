import SwiftUI
import WatchKit
import WatchConnectivity
import AVFoundation

@main struct DoppikoWatch: App {
    var body: some Scene { WindowGroup { WatchChat() } }
}

@MainActor final class Relay: NSObject, ObservableObject, WCSessionDelegate, AVAudioRecorderDelegate {
    @Published var status = ""
    @Published var busy = false
    @Published var stage = ""
    @Published var recording = false
    @Published var answer = ""
    let voice = AVSpeechSynthesizer()
    var recorder: AVAudioRecorder?
    @Published var preview: UIImage?
    var photoID = ""
    var model = ChatModel.terra
    override init() {
        super.init()
        WCSession.default.delegate = self
        WCSession.default.activate()
    }
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    func send(_ action: String, text: String? = nil, audio: Data? = nil) {
        guard !busy else { return }
        guard WCSession.default.isReachable else { status = "Откройте Doppiko на iPhone"; return }
        voice.stopSpeaking(at:.immediate)
        busy = true
        status = ""
        var body: [String:Any] = ["action":action,"model":model.rawValue,"photo":stage == "photo"]
        body["id"] = photoID
        body["text"] = text
        body["audio"] = audio
        WCSession.default.sendMessage(body) { result in
            Task { @MainActor in
                self.busy = false
                if let error = result["error"] as? String {
                    self.status = error
                    if action == "snap" { self.stage = "" }
                } else if let value = result["stage"] as? String {
                    self.stage = value
                    self.photoID = result["id"] as? String ?? ""
                    self.preview = (result["thumb"] as? Data).flatMap { UIImage(data:$0) }
                } else if let answer = result["answer"] as? String {
                    self.answer = answer
                    self.stage = ""
                }
            }
        } errorHandler: { _ in
            Task { @MainActor in
                self.busy = false
                self.status = "Связь прервалась. Проверьте чат на iPhone"
            }
        }
    }
    func mic() {
        if recording { recorder?.stop(); return }
        voice.stopSpeaking(at:.immediate)
        let session = AVAudioSession.sharedInstance()
        busy = true
        session.requestRecordPermission { allowed in
            Task { @MainActor in
                self.busy = false
                guard allowed else { self.status = "Разрешите микрофон"; return }
                do {
                    try session.setCategory(.record)
                    try session.setActive(true)
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("speech.m4a")
                    let record = try AVAudioRecorder(url:url, settings:[
                        AVFormatIDKey:kAudioFormatMPEG4AAC, AVSampleRateKey:16000,
                        AVNumberOfChannelsKey:1, AVEncoderBitRateKey:20000])
                    record.delegate = self
                    self.recorder = record
                    self.recording = record.record(forDuration:18)
                    self.status = self.recording ? "Говорите · до 18 с" : "Микрофон занят"
                } catch { self.status = error.localizedDescription }
            }
        }
    }
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let url = recorder.url
        Task { @MainActor in
            recording = false
            try? AVAudioSession.sharedInstance().setActive(false)
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            defer { try? FileManager.default.removeItem(at:url) }
            guard flag, let data = try? Data(contentsOf:url), data.count < 60000 else {
                status = "Повторите короче"; return
            }
            send("ask",audio:data)
        }
    }
}

struct WatchChat: View {
    @StateObject private var link = Relay()
    @AppStorage("chat.model") private var model = ChatModel.terra
    @State private var text = ""
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing:8) {
                    ModelMenu().disabled(link.busy || link.recording)
                    HStack {
                        Button { link.mic() } label: {
                            Image(systemName:link.recording ? "stop.fill" : "mic.fill").font(.title3)
                        }.tint(link.recording ? .red : .purple).accessibilityLabel(link.recording ? "Отправить" : "Записать")
                        Button { link.send(link.stage == "camera" ? "snap" : "camera") } label: {
                            Image(systemName:link.stage == "camera" ? "camera.circle.fill" : "camera").font(.title3)
                        }.tint(link.stage == "camera" ? .green : .gray).disabled(link.recording)
                        .accessibilityLabel(link.stage == "camera" ? "Снять" : "Камера iPhone")
                    }.disabled(link.busy)
                    if link.busy { ProgressView() }
                    if !link.status.isEmpty { Text(link.status).font(.caption).foregroundStyle(.orange) }
                    if link.stage == "camera" { Text("Нажмите ещё раз для снимка").font(.caption) }
                    if link.stage == "photo" {
                        if let thumb = link.preview { Image(uiImage:thumb).resizable().scaledToFit().frame(maxHeight:96).cornerRadius(12) }
                        Button("Убрать из запроса") { link.stage = ""; link.preview = nil }.disabled(link.busy || link.recording)
                        Label("Фото в чате",systemImage:"photo").foregroundStyle(.mint)
                    }
                    TextField("Вопрос",text:$text).disabled(link.recording || link.busy)
                    if !text.isEmpty || link.stage == "photo" {
                        Button(text.isEmpty ? "Описать фото" : "Отправить") {
                            link.send("ask",text:text.isEmpty ? "Опиши это фото" : text)
                        }.disabled(link.recording || link.busy)
                    }
                    if !link.answer.isEmpty {
                        HStack {
                            Button { link.voice.stopSpeaking(at:.immediate); link.voice.speak(AVSpeechUtterance(string:link.answer)) } label: { Image(systemName:"speaker.wave.2") }.accessibilityLabel("Слушать")
                            Button { link.voice.stopSpeaking(at:.immediate) } label: { Image(systemName:"stop.fill") }.accessibilityLabel("Стоп")
                        }.disabled(link.recording)
                        Text(link.answer).frame(maxWidth:.infinity, alignment:.leading)
                    }
                }.animation(.easeInOut(duration:0.22),value:link.stage)
            }.navigationTitle("Doppiko")
        }.onAppear { link.model = model }
        .onChange(of:model) { link.model = $0 }
        .onChange(of:link.answer) { _ in text = "" }
    }
}
