import AppKit
import AVFoundation
import Combine

struct VoiceRecording {
    let data: Data
    let duration: TimeInterval
    let fileName: String
}

enum VoiceCaptureError: LocalizedError {
    case denied, unavailable, tooShort, cancelled
    var errorDescription: String? {
        switch self {
        case .denied: return "Разрешите Doppiko доступ к микрофону в настройках macOS."
        case .unavailable: return "Не удалось включить микрофон. Проверьте выбранное устройство ввода."
        case .tooShort: return "Запись слишком короткая. Удерживайте Control + Option, пока говорите."
        case .cancelled: return "Запись отменена."
        }
    }
}

/// Records only while requested. Recognition and voice synthesis are performed
/// by OpenAI elsewhere; no macOS speech-recognition service is used.
@MainActor
final class VoiceCapture: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published private(set) var isRecording = false
    @Published private(set) var level: Double = 0
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var error: String?
    var onLimitReached: (() -> Void)?
    var onFailure: ((String) -> Void)?
    let maximumDuration: TimeInterval = 30

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var meterTimer: Timer?
    private var generation = UUID()
    private var limitNotified = false

    func start() async throws {
        cancel()
        let token = generation
        error = nil
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        let permitted: Bool
        if status == .notDetermined {
            permitted = await AVCaptureDevice.requestAccess(for: .audio)
        } else {
            permitted = status == .authorized
        }
        try Task.checkCancellation()
        guard generation == token else { throw VoiceCaptureError.cancelled }
        guard permitted else {
            error = VoiceCaptureError.denied.localizedDescription
            throw VoiceCaptureError.denied
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("doppiko-voice-\(UUID().uuidString).m4a")
        do {
            let audio = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000.0,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
            ])
            audio.delegate = self
            audio.isMeteringEnabled = true
            guard audio.prepareToRecord(), audio.record(forDuration: maximumDuration) else {
                throw VoiceCaptureError.unavailable
            }
            recordingURL = url
            recorder = audio
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            isRecording = true
            elapsed = 0
            level = 0
            limitNotified = false
            meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMeter() }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            self.error = VoiceCaptureError.unavailable.localizedDescription
            throw VoiceCaptureError.unavailable
        }
    }

    func stop() throws -> VoiceRecording {
        guard let audio = recorder, let url = recordingURL else { throw VoiceCaptureError.cancelled }
        let duration = max(elapsed, audio.currentTime)
        meterTimer?.invalidate()
        meterTimer = nil
        audio.stop()
        audio.delegate = nil
        recorder = nil
        recordingURL = nil
        isRecording = false
        level = 0
        generation = UUID()
        defer { try? FileManager.default.removeItem(at: url) }
        guard duration >= 0.25 else { throw VoiceCaptureError.tooShort }
        let data = try Data(contentsOf: url)
        guard data.count >= 128 else { throw VoiceCaptureError.unavailable }
        return VoiceRecording(data: data, duration: min(duration, maximumDuration), fileName: "voice.m4a")
    }

    func cancel() {
        generation = UUID()
        meterTimer?.invalidate()
        meterTimer = nil
        recorder?.delegate = nil
        recorder?.stop()
        recorder = nil
        if let url = recordingURL { try? FileManager.default.removeItem(at: url) }
        recordingURL = nil
        isRecording = false
        level = 0
        elapsed = 0
    }

    private func updateMeter() {
        guard let audio = recorder else { return }
        audio.updateMeters()
        elapsed = max(elapsed, audio.currentTime)
        let power = Double(audio.averagePower(forChannel: 0))
        let next = power.isFinite ? min(1, max(0, (power + 55) / 55)) : 0
        level = level * 0.65 + next * 0.35
        if elapsed >= maximumDuration - 0.15 { notifyLimit() }
    }

    private func notifyLimit() {
        guard !limitNotified else { return }
        limitNotified = true
        if let callback = onLimitReached { callback() }
        else {
            recorder?.stop()
            isRecording = false
            level = 0
            meterTimer?.invalidate()
            meterTimer = nil
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            if flag { self.notifyLimit() }
            else {
                let message = VoiceCaptureError.unavailable.localizedDescription
                self.error = message
                self.cancel()
                self.onFailure?(message)
            }
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            let message = VoiceCaptureError.unavailable.localizedDescription
            self.error = message
            self.cancel()
            self.onFailure?(message)
        }
    }
}
