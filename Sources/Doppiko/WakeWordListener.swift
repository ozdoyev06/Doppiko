import AppKit
import AVFoundation
import Combine
import Speech

enum WakeWordListeningState: String { case stopped, armed, listening, unavailable }
enum WakeWordRecognitionBackend: String { case onDeviceSpeech, systemCommands }

enum WakeWordError: LocalizedError {
    case microphonePermission, localRecognitionUnavailable, audioUnavailable, audioInterrupted, inputLimit
    var errorDescription: String? {
        switch self {
        case .microphonePermission: return "Allow microphone access before enabling voice activation."
        case .localRecognitionUnavailable: return "Local voice activation is unavailable on this Mac. Use the keyboard shortcut."
        case .audioUnavailable: return "Voice activation could not start the selected microphone."
        case .audioInterrupted: return "Voice activation stopped because the audio input changed or was interrupted."
        case .inputLimit: return "The voice command reached the 8 MB audio limit. Try a shorter command."
        }
    }
}

/// Explicitly enabled, local-only wake recognition. OpenAI transcription,
/// history, screen capture and budgeting remain owned by AppModel.
@MainActor
final class WakeWordListener: NSObject, ObservableObject, NSSpeechRecognizerDelegate {
    @Published private(set) var state: WakeWordListeningState = .stopped
    @Published private(set) var level: Double = 0
    @Published private(set) var status = "Voice activation is off"
    private(set) var backend: WakeWordRecognitionBackend?
    var isArmed: Bool { state == .armed }
    var isRecordingCommand: Bool { state == .listening }
    var onWake: (() -> Void)?
    var onRecording: ((Bool) -> Void)?
    var onCommand: ((VoiceRecording) -> Void)?
    var onSilence: (() -> Void)?
    var onFailure: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var legacy: NSSpeechRecognizer?
    private var speechRecognizer: SFSpeechRecognizer?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var speechTask: SFSpeechRecognitionTask?
    private var configurationObserver: NSObjectProtocol?
    private var generation = UUID()
    private var policy = WakeWordPolicy()
    private var ring = WakeAudioRing()
    private var commandPCM = Data()
    private var commandStartedAt: TimeInterval = 0
    private var lastSFWordEnd: TimeInterval = 0

    /// Metadata only. This does not request permission, capture audio, start
    /// recognition, or download assets.
    static func supportsOnDeviceRecognition(locale: Locale) -> Bool {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    func start(locale: Locale) async throws {
        stop()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw WakeWordError.microphonePermission }
        try Task.checkCancellation()
        let token = generation
        policy = .init(); ring = .init(); commandPCM = Data(); lastSFWordEnd = 0
        let audio = AVAudioEngine()
        let node = audio.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(WakeWordPolicy.sampleRate), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: output) else { throw WakeWordError.audioUnavailable }

        // Never clear requiresOnDeviceRecognition to work around missing assets.
        if let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
           recognizer.supportsOnDeviceRecognition, SFSpeechRecognizer.authorizationStatus() == .authorized {
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.contextualStrings = WakeWordPolicy.names
            speechRecognizer = recognizer; speechRequest = request; backend = .onDeviceSpeech
            speechTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    if let result { self.receive(result, token: token) }
                    if error != nil, self.generation == token { self.fail(.localRecognitionUnavailable) }
                }
            }
        } else {
            guard let recognizer = NSSpeechRecognizer() else { throw WakeWordError.localRecognitionUnavailable }
            recognizer.commands = WakeWordPolicy.names
            recognizer.listensInForegroundOnly = false
            recognizer.blocksOtherRecognizers = false
            recognizer.displayedCommandsTitle = "Doppiko"
            recognizer.delegate = self
            legacy = recognizer; backend = .systemCommands
        }

        let request = speechRequest
        let inbox = WakeAudioInbox()
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request?.append(buffer)
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * output.sampleRate / format.sampleRate) + 32)
            guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
            var provided = false
            var error: NSError?
            let conversion = converter.convert(to: converted, error: &error) { _, inputStatus in
                if provided { inputStatus.pointee = .noDataNow; return nil }
                provided = true; inputStatus.pointee = .haveData; return buffer
            }
            var chunk: WakeAudioChunk?
            if conversion != .error, error == nil, converted.frameLength > 0, let samples = converted.int16ChannelData?[0] {
                let count = Int(converted.frameLength)
                var squared = 0.0
                for index in 0..<count { let sample = Double(samples[index]) / 32768; squared += sample * sample }
                let rms = sqrt(squared / Double(count))
                chunk = .init(pcm: Data(bytes: samples, count: count * 2), dbFS: 20 * log10(max(0.00001, rms)))
            }
            if inbox.offer(chunk, failed: conversion == .error || error != nil) {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    let batch = inbox.take()
                    if batch.failed { self.fail(.audioInterrupted); return }
                    for chunk in batch.chunks {
                        guard self.generation == token else { return }
                        self.receive(chunk)
                    }
                }
            }
        }
        engine = audio
        do {
            audio.prepare()
            try audio.start()
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            state = .armed
            status = backend == .onDeviceSpeech ? "Listening for Doppiko on this Mac" : "Say Doppiko, then your request"
            legacy?.startListening()
            configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                object: audio, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { guard let self, self.generation == token else { return }; self.fail(.audioInterrupted) }
                }
        } catch {
            stop()
            if error is CancellationError { throw error }
            throw WakeWordError.audioUnavailable
        }
    }

    /// Quietly releases both local recognition and input. Call before manual
    /// PTT, generated speech, lock/sleep, task work, or changing preferences.
    func stop() {
        generation = UUID()
        legacy?.delegate = nil; legacy?.stopListening(); legacy = nil
        speechTask?.cancel(); speechTask = nil
        speechRequest?.endAudio(); speechRequest = nil; speechRecognizer = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver); self.configurationObserver = nil }
        if let engine { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        engine = nil
        let wasRecording = isRecordingCommand
        state = .stopped; level = 0; status = "Voice activation is off"
        backend = nil; commandPCM = Data(); ring = .init(); policy = .init()
        if wasRecording { onRecording?(false) }
    }

    /// The mic/send control can finish a wake command before the pause timer.
    /// A wake-only interaction remains quiet and never reaches transcription.
    func finishCommandNow() {
        guard isRecordingCommand else { return }
        guard policy.hasCommandSpeech, backend != .onDeviceSpeech || policy.hasCommandWords else {
            stop(); onSilence?(); return
        }
        completeCommand()
    }

    func speechRecognizer(_ sender: NSSpeechRecognizer, didRecognizeCommand command: String) {
        guard sender === legacy, isArmed, WakeWordPolicy.isWakeName(command) else { return }
        beginCommand(wakeEnd: ring.endTime, legacy: true)
    }

    private func receive(_ result: SFSpeechRecognitionResult, token: UUID) {
        let segments = result.bestTranscription.segments
        if isArmed, let wake = segments.last(where: { WakeWordPolicy.isWakeName($0.substring) }) {
            lastSFWordEnd = wake.timestamp + wake.duration
            beginCommand(wakeEnd: lastSFWordEnd, legacy: false)
        }
        guard isRecordingCommand else { return }
        if segments.contains(where: { $0.timestamp >= lastSFWordEnd - 0.02 && !WakeWordPolicy.isWakeName($0.substring)
            && $0.substring.unicodeScalars.contains(where: CharacterSet.letters.contains) }) {
            policy.markCommandWords()
        }
    }

    private func beginCommand(wakeEnd: TimeInterval, legacy isLegacy: Bool) {
        guard isArmed else { return }
        let now = ring.endTime
        // Legacy recognizers expose no timestamps; retain a short pre-roll but
        // require new speech after their callback to reject a wake-only call.
        commandStartedAt = max(0, isLegacy ? now - 1.25 : wakeEnd - 0.04)
        commandPCM = ring.pcm(since: commandStartedAt)
        policy.begin(wakeTime: wakeEnd, deliveredAt: now, requiresFreshSpeech: isLegacy, requiresWords: !isLegacy)
        if !isLegacy {
            // SF callbacks can arrive after the command's leading words. The
            // matching audio already exists in the ring; replay its VAD state
            // as well as preserving its samples for the eventual upload.
            for entry in ring.chunks(since: wakeEnd) {
                policy.observeBufferedAudio(dbFS: entry.chunk.dbFS, endingAt: entry.endingAt,
                                            duration: entry.chunk.duration)
            }
        }
        state = .listening; status = "Listening"
        let token = generation
        onWake?()
        // The owner may reject a wake during cooldown, shutdown, or a
        // permission change. Do not publish ready after that cancellation.
        guard generation == token, isRecordingCommand else { return }
        onRecording?(true)
    }

    private func receive(_ chunk: WakeAudioChunk) {
        guard state == .armed || state == .listening else { return }
        ring.append(chunk)
        if isRecordingCommand { commandPCM.append(chunk.pcm) }
        let nextLevel = min(1, max(0, (chunk.dbFS + 55) / 55))
        if isRecordingCommand { level = level * 0.65 + nextLevel * 0.35 }
        let decision = policy.observe(dbFS: chunk.dbFS, endingAt: ring.endTime, duration: chunk.duration, pcmBytes: commandPCM.count)
        switch decision {
        case .none: break
        case .quietCancel:
            stop(); onSilence?()
        case .inputLimit:
            fail(.inputLimit)
        case .submit:
            completeCommand()
        }
    }

    private func completeCommand() {
        let pcm = commandPCM
        let duration = Double(pcm.count) / Double(WakeWordPolicy.sampleRate * 2)
        guard duration > 0.2, pcm.count <= WakeWordPolicy.maximumPCMBytes else { stop(); onSilence?(); return }
        let recording = VoiceRecording(data: WakeWordPolicy.wav(pcm: pcm), duration: duration, fileName: "doppiko-command.wav")
        stop(); onCommand?(recording)
    }

    private func fail(_ error: WakeWordError) {
        stop(); state = .unavailable; status = error.localizedDescription
        onFailure?(error.localizedDescription)
    }
}

/// One main-actor drain at a time; a blocked UI cannot grow an unbounded queue
/// of audio Tasks. Overflow cancels instead of uploading truncated audio.
private final class WakeAudioInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [WakeAudioChunk] = []
    private var pending = false
    private var failed = false
    func offer(_ chunk: WakeAudioChunk?, failed: Bool) -> Bool {
        lock.withLock {
            self.failed = self.failed || failed
            if let chunk {
                if chunks.count < 64 { chunks.append(chunk) } else { self.failed = true }
            }
            guard !pending else { return false }
            pending = true; return true
        }
    }
    func take() -> (chunks: [WakeAudioChunk], failed: Bool) {
        lock.withLock {
            let result = (chunks, failed)
            chunks = []; failed = false; pending = false
            return result
        }
    }
}
