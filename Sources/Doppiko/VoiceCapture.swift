import AppKit
import AVFoundation
import Combine
import CoreAudio

struct VoiceRecording {
    let data: Data
    let duration: TimeInterval
    let fileName: String
}

/// AAC stays the normal, compact upload format. PCM avoids its encoder and
/// sample-rate conversion path when two fresh AAC recorders cannot start.
enum VoiceRecorderSettings {
    static func settings(for url: URL, inputSampleRate: Double) -> [String: Any] {
        if url.pathExtension.lowercased() == "wav" {
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: inputSampleRate.isFinite && inputSampleRate > 0 ? inputSampleRate : 48_000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        }
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 24_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
    }

    /// Inspect the current input only; never select or change an audio device.
    static func defaultInputSampleRate() -> Double {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &device) == noErr, device != kAudioObjectUnknown else { return 48_000 }
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        var rate: Double = 0
        size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr,
              rate.isFinite, rate > 0 else { return 48_000 }
        return rate
    }
}

enum VoiceCaptureError: LocalizedError, Equatable {
    case denied, unavailable, storageUnavailable, noSignal, tooShort, cancelled, interrupted
    var errorDescription: String? {
        switch self {
        case .denied: return "Разрешите Doppiko доступ к микрофону в настройках macOS."
        case .unavailable: return "Не удалось включить микрофон. Проверьте выбранное устройство ввода."
        case .storageUnavailable: return "На диске недостаточно места для записи голоса. Освободите место и повторите запись."
        case .noSignal: return "Микрофон не записал звук. Проверьте устройство ввода и уровень микрофона в настройках macOS."
        case .tooShort: return "Запись слишком короткая. Удерживайте Control + Option, пока говорите."
        case .cancelled: return "Запись отменена."
        case .interrupted: return "Запись прервалась до отправки. Команда не отправлена; проверьте микрофон и повторите запись."
        }
    }
}

/// Small recorder boundary keeps duration and completion behavior testable
/// without opening a microphone or substituting the transcription service.
@MainActor
protocol VoiceRecorderBackend: AnyObject {
    var currentTime: TimeInterval { get }
    var isRecording: Bool { get }
    var onFinish: ((Bool) -> Void)? { get set }
    var onEncodingError: (() -> Void)? { get set }
    var encodingFailure: NSError? { get }
    func prepareToRecord() -> Bool
    func record() -> Bool
    func record(forDuration duration: TimeInterval) -> Bool
    func stop()
    func updateMeters()
    func averagePower(forChannel channel: Int) -> Float
}

extension VoiceRecorderBackend {
    var encodingFailure: NSError? { nil }
}

@MainActor
private final class SystemVoiceRecorder: NSObject, VoiceRecorderBackend, AVAudioRecorderDelegate {
    private let audio: AVAudioRecorder
    var onFinish: ((Bool) -> Void)?
    var onEncodingError: (() -> Void)?
    private(set) var encodingFailure: NSError?
    var currentTime: TimeInterval { audio.currentTime }
    var isRecording: Bool { audio.isRecording }

    init(url: URL) throws {
        let rate = url.pathExtension.lowercased() == "wav" ? VoiceRecorderSettings.defaultInputSampleRate() : 24_000
        audio = try AVAudioRecorder(url: url, settings: VoiceRecorderSettings.settings(for: url, inputSampleRate: rate))
        super.init()
        audio.delegate = self
        audio.isMeteringEnabled = true
    }
    func prepareToRecord() -> Bool { audio.prepareToRecord() }
    func record() -> Bool { audio.record() }
    func record(forDuration duration: TimeInterval) -> Bool { audio.record(forDuration: duration) }
    func stop() { audio.stop() }
    func updateMeters() { audio.updateMeters() }
    func averagePower(forChannel channel: Int) -> Float { audio.averagePower(forChannel: channel) }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.audio === recorder else { return }
            self.onFinish?(flag)
        }
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.audio === recorder else { return }
            self.encodingFailure = error as NSError?
            self.onEncodingError?()
        }
    }
}

/// Records only while requested. Manual recording ends on an explicit stop,
/// never because the user spoke for thirty seconds or paused. Recognition and
/// synthesis are performed by OpenAI elsewhere.
@MainActor
final class VoiceCapture: NSObject, ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var level: Double = 0
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var error: String?
    var onLimitReached: (() -> Void)?
    var onFailure: ((String) -> Void)?
    static let timedMaximumDuration: TimeInterval = 30
    /// Pipeline metadata only: no audio, paths, localized errors or user data.
    private(set) var startupDiagnostic: [String: Any] = [:]

    private let makeRecorder: @MainActor (URL) throws -> any VoiceRecorderBackend
    private let permissionProvider: @MainActor () async -> Bool
    private var recorder: (any VoiceRecorderBackend)?
    private var recordingURL: URL?
    private var meterTimer: Timer?
    private var generation = UUID()
    private var limitNotified = false
    private var autoFinish = false

    init(recorderFactory: (@MainActor (URL) throws -> any VoiceRecorderBackend)? = nil,
         permissionProvider: (@MainActor () async -> Bool)? = nil) {
        makeRecorder = recorderFactory ?? { try SystemVoiceRecorder(url: $0) }
        self.permissionProvider = permissionProvider ?? {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .notDetermined { return await AVCaptureDevice.requestAccess(for: .audio) }
            return status == .authorized
        }
        super.init()
    }

    func start(autoFinish: Bool = false) async throws {
        cancel()
        let token = generation
        error = nil
        startupDiagnostic = ["stage": "permission", "attempt": 0]
        let permitted = await permissionProvider()
        try checkStartup(token)
        guard permitted else {
            startupDiagnostic = ["stage": "permission", "attempt": 0,
                                 "errorDomain": "Doppiko.VoiceCapture", "errorCode": 3]
            error = VoiceCaptureError.denied.localizedDescription
            throw VoiceCaptureError.denied
        }
        for attempt in 1...3 {
            try checkStartup(token)
            let fileExtension = attempt == 3 ? "wav" : "m4a"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("doppiko-voice-\(UUID().uuidString).\(fileExtension)")
            var candidate: (any VoiceRecorderBackend)?
            var stage = "create"
            startupDiagnostic = ["stage": stage, "attempt": attempt, "format": fileExtension]
            do {
                let audio = try makeRecorder(url)
                candidate = audio
                try checkStartup(token)
                stage = "prepare"
                startupDiagnostic = ["stage": stage, "attempt": attempt, "format": fileExtension]
                guard audio.prepareToRecord() else { throw StartupFailure.prepare }
                try checkStartup(token)
                stage = "record"
                startupDiagnostic = ["stage": stage, "attempt": attempt, "format": fileExtension]
                let started = autoFinish ? audio.record(forDuration: Self.timedMaximumDuration) : audio.record()
                guard started, audio.isRecording else { throw StartupFailure.record }
                try checkStartup(token)
                recordingURL = url
                recorder = audio
                self.autoFinish = autoFinish
                audio.onFinish = { [weak self, weak audio] success in
                    guard let self, let audio, self.generation == token, self.recorder === audio else { return }
                    self.recorderFinished(successfully: success)
                }
                audio.onEncodingError = { [weak self, weak audio] in
                    guard let self, let audio, self.generation == token, self.recorder === audio else { return }
                    self.recordingFailed(underlying: audio.encodingFailure)
                }
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                isRecording = true
                elapsed = 0
                level = 0
                limitNotified = false
                let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateMeter() }
                }
                meterTimer = timer
                RunLoop.main.add(timer, forMode: .common)
                // A recovered attempt must not retain an obsolete failure.
                startupDiagnostic = ["stage": "completed", "attempt": attempt, "format": fileExtension]
                return
            } catch {
                candidate?.onFinish = nil
                candidate?.onEncodingError = nil
                candidate?.stop()
                candidate = nil
                try? FileManager.default.removeItem(at: url)
                // A cancelled older attempt must not overwrite a newer one's
                // recorder or diagnostic metadata.
                guard generation == token else { throw VoiceCaptureError.cancelled }
                if error is CancellationError || Task.isCancelled {
                    startupDiagnostic = ["stage": "cancelled", "attempt": attempt]
                    throw CancellationError()
                }
                let storage = Self.storageError(in: error)
                let underlying = storage ?? (error as? StartupFailure)?.diagnosticError ?? (error as NSError)
                startupDiagnostic = ["stage": stage, "attempt": attempt, "format": fileExtension,
                                     "errorDomain": Self.diagnosticDomain(underlying.domain),
                                     "errorCode": underlying.code]
                if storage != nil {
                    self.error = VoiceCaptureError.storageUnavailable.localizedDescription
                    throw VoiceCaptureError.storageUnavailable
                }
                // A false AAC prepare/start gets one fresh AAC retry, then a
                // PCM fallback. Construction and storage failures are never
                // hidden by trying another encoder or device.
                if error is StartupFailure, attempt < 3 {
                    do { try await Task.sleep(nanoseconds: 150_000_000) }
                    catch {
                        if generation == token { startupDiagnostic = ["stage": "cancelled", "attempt": attempt] }
                        throw error
                    }
                    try checkStartup(token)
                    continue
                }
                self.error = VoiceCaptureError.unavailable.localizedDescription
                throw VoiceCaptureError.unavailable
            }
        }
    }

    private func checkStartup(_ token: UUID) throws {
        try Task.checkCancellation()
        guard generation == token else { throw VoiceCaptureError.cancelled }
    }

    private enum StartupFailure: Error, Equatable {
        case prepare, record
        var diagnosticError: NSError {
            NSError(domain: "Doppiko.VoiceCapture", code: self == .prepare ? 1 : 2)
        }
    }

    private static func diagnosticDomain(_ domain: String) -> String {
        let known: Set<String> = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain,
                                  AVFoundationErrorDomain, "com.apple.coreaudio.avfaudio",
                                  "com.apple.coreaudio", "Doppiko.VoiceCapture"]
        return known.contains(domain) ? domain : "other"
    }

    private static func storageError(in error: Error) -> NSError? {
        var pending = [error as NSError]
        var seen = Set<ObjectIdentifier>()
        while let current = pending.popLast(), seen.count < 16 {
            guard seen.insert(ObjectIdentifier(current)).inserted else { continue }
            if current.domain == NSPOSIXErrorDomain && current.code == 28
                || current.domain == NSCocoaErrorDomain && current.code == CocoaError.Code.fileWriteOutOfSpace.rawValue {
                return current
            }
            if let nested = current.userInfo[NSUnderlyingErrorKey] as? NSError { pending.append(nested) }
            if let multiple = current.userInfo["NSMultipleUnderlyingErrors"] as? [NSError] {
                pending.append(contentsOf: multiple.prefix(16))
            }
        }
        return nil
    }

    func stop() throws -> VoiceRecording {
        guard let audio = recorder, let url = recordingURL else { throw VoiceCaptureError.cancelled }
        let duration = max(elapsed, audio.currentTime)
        meterTimer?.invalidate()
        meterTimer = nil
        generation = UUID()
        recorder = nil
        recordingURL = nil
        isRecording = false
        level = 0
        audio.onFinish = nil
        audio.onEncodingError = nil
        audio.stop()
        defer { try? FileManager.default.removeItem(at: url) }
        guard duration >= 0.25 else { throw VoiceCaptureError.tooShort }
        do {
            let data = try Data(contentsOf: url)
            guard data.count >= 128 else { throw VoiceCaptureError.unavailable }
            let result = try VoiceSignalConditioning.prepare(url: url, duration: duration, original: data)
            startupDiagnostic.merge(result.diagnostics) { _, next in next }
            return result.recording
        } catch {
            if error as? VoiceCaptureError == .noSignal { startupDiagnostic["signalConditioning"] = "no_signal" }
            if Self.storageError(in: error) != nil {
                self.error = VoiceCaptureError.storageUnavailable.localizedDescription
                throw VoiceCaptureError.storageUnavailable
            }
            self.error = error.localizedDescription
            throw error
        }
    }

    func cancel() {
        generation = UUID()
        meterTimer?.invalidate()
        meterTimer = nil
        recorder?.onFinish = nil
        recorder?.onEncodingError = nil
        recorder?.stop()
        recorder = nil
        if let url = recordingURL { try? FileManager.default.removeItem(at: url) }
        recordingURL = nil
        isRecording = false
        level = 0
        elapsed = 0
        autoFinish = false
    }

    /// The same poll is exercised by tests with a synthetic recorder clock.
    func updateMeter() {
        guard let audio = recorder else { return }
        audio.updateMeters()
        elapsed = max(elapsed, audio.currentTime)
        let power = Double(audio.averagePower(forChannel: 0))
        let next = power.isFinite ? min(1, max(0, (power + 55) / 55)) : 0
        level = level * 0.65 + next * 0.35
        if autoFinish && elapsed >= Self.timedMaximumDuration - 0.15 { notifyLimit() }
    }

    private func notifyLimit() {
        guard autoFinish, !limitNotified else { return }
        limitNotified = true
        if let callback = onLimitReached { callback() }
        else { cancel() }
    }

    /// The optional wake listener owns its own PCM stream. It can reuse the
    /// isolated UI meter without impersonating an AVAudioRecorder session.
    func updateExternalLevel(_ value: Double) {
        guard recorder == nil, !isRecording else { return }
        let next = value.isFinite ? min(1, max(0, value)) : 0
        if abs(level - next) > 0.001 { level = next }
    }

    private func recorderFinished(successfully flag: Bool) {
        guard let audio = recorder else { return }
        elapsed = max(elapsed, audio.currentTime)
        if flag && autoFinish && elapsed >= Self.timedMaximumDuration - 0.15 {
            notifyLimit()
        } else { recordingFailed() }
    }

    private func recordingFailed(underlying: Error? = nil) {
        let storage = underlying.flatMap(Self.storageError(in:))
        let failure = storage == nil ? VoiceCaptureError.interrupted : .storageUnavailable
        let message = failure.localizedDescription
        startupDiagnostic["recordingFailure"] = storage == nil ? "interrupted" : "storage"
        if let storage {
            startupDiagnostic["errorDomain"] = Self.diagnosticDomain(storage.domain)
            startupDiagnostic["errorCode"] = storage.code
        }
        error = message
        cancel()
        onFailure?(message)
    }
}
