import AppKit
import AVFoundation
import Foundation

@MainActor
protocol StreamedSpeechOutput: AnyObject {
    var isReadyToPlay: Bool { get }
    var receivedAudio: Bool { get }
    var onPlaybackStarted: (() -> Void)? { get set }
    var onUtterancePlaybackStarted: ((String) -> Void)? { get set }
    var hasQueuedPlayback: Bool { get }
    var queuedPlaybackSeconds: TimeInterval { get }
    func beginGestureBuffering()
    func finishUtterance()
    func begin() throws
    func appendPCM(_ data: Data, utterance: String?)
    func finish() async throws
    func stop()
}

extension StreamedSpeechOutput {
    var hasQueuedPlayback: Bool { false }
    var queuedPlaybackSeconds: TimeInterval { hasQueuedPlayback ? .infinity : 0 }
    func beginGestureBuffering() {}
    func finishUtterance() {}
    func appendPCM(_ data: Data) { appendPCM(data, utterance: nil) }
}

/// A replaceable output-only graph. Keeping the stream's PCM ownership outside
/// AVAudioEngine lets a route change rebuild hardware without another TTS call.
@MainActor
protocol SpeechPlaybackGraph: AnyObject {
    var isRunning: Bool { get }
    var outputFormat: SpeechOutputFormat { get }
    var renderedSourceFrames: Int64? { get }
    var onConfigurationChange: (() -> Void)? { get set }
    func start() throws
    func schedule(_ pcm: Data, completion: @escaping @MainActor () -> Void) throws
    func play()
    func stop()
}

@MainActor
private final class NativeSpeechPlaybackGraph: SpeechPlaybackGraph {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000,
                                       channels: 1, interleaved: false)!
    private var observer: NSObjectProtocol?
    var onConfigurationChange: (() -> Void)?
    var isRunning: Bool { engine.isRunning }
    var outputFormat: SpeechOutputFormat { SpeechOutputFormat(engine.outputNode.inputFormat(forBus: 0)) }
    var renderedSourceFrames: Int64? {
        guard let render = node.lastRenderTime, let time = node.playerTime(forNodeTime: render),
              time.sampleRate.isFinite, time.sampleRate > 0 else { return nil }
        let frame = Double(time.sampleTime) * 24_000 / time.sampleRate
        guard frame.isFinite, frame >= 0, frame < Double(Int64.max) else { return nil }
        return Int64(frame)
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    func start() throws {
        guard outputFormat.isUsable else { throw StreamedSpeechError.format }
        engine.attach(node)
        // The mixer-to-output format follows hardware; source PCM stays 24 kHz.
        engine.connect(node, to: engine.mainMixerNode, format: format)
        guard outputFormat.isUsable else { throw StreamedSpeechError.format }
        engine.prepare()
        guard outputFormat.isUsable else { throw StreamedSpeechError.format }
        try engine.start()
        guard isRunning, outputFormat.isUsable else { throw StreamedSpeechError.format }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: nil) { [weak self] _ in
            // Never tear down the graph on Apple's internal notification queue.
            Task { @MainActor [weak self] in self?.onConfigurationChange?() }
        }
    }
    func schedule(_ pcm: Data, completion: @escaping @MainActor () -> Void) throws {
        let count = pcm.count / 2
        guard isRunning, outputFormat.isUsable, pcm.count % 2 == 0, count > 0,
              count <= Int(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { throw StreamedSpeechError.format }
        pcm.withUnsafeBytes { raw in
            let source = raw.bindMemory(to: UInt8.self)
            for index in 0..<count {
                let bits = UInt16(source[index * 2]) | (UInt16(source[index * 2 + 1]) << 8)
                samples[index] = Float(Int16(bitPattern: bits)) / 32_768
            }
        }
        buffer.frameLength = AVAudioFrameCount(count)
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                // A system reset may flush callbacks before the queued main-
                // actor configuration handler runs. It is not played audio.
                guard self?.isRunning == true else { return }
                completion()
            }
        }
    }
    func play() { node.play() }
    func stopOwnedOutputForCheck() {
        engine.stop()
        onConfigurationChange?()
    }
    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        onConfigurationChange = nil
        node.stop(); engine.stop(); node.reset()
        if engine.attachedNodes.contains(node) { engine.detach(node) }
    }
}

/// Output-only player for OpenAI's mono, 24 kHz, signed little-endian PCM16.
/// It never creates an input node, installs an input tap, or opens a microphone.
@MainActor
final class StreamedSpeechPlayer: StreamedSpeechOutput {
    private struct PendingBuffer {
        var pcm: Data
        var start: Int64
        var earliestPlaybackTime: TimeInterval?
        var end: Int64 { start + Int64(pcm.count / 2) }
    }
    private var graph: (any SpeechPlaybackGraph)?
    private var graphGeneration = UUID()
    private var graphStartFrame: Int64 = 0
    private var sleepObserver: NSObjectProtocol?
    private var state = SpeechOutputState()
    private var pending: [PendingBuffer] = []
    private var playbackStarted = false
    private var graphPlaying = false
    private var earliestQueueEndTime: TimeInterval?
    private var danglingByte: UInt8?
    private var scheduledFrames: Int64 = 0
    private var confirmedFrames: Int64 = 0
    private var renderedFrames: Int64 = 0
    private var captions = SpeechCaptionSchedule()
    private var captionTimer: Timer?
    private var recoveryTask: Task<Void, Never>?
    private var rebuildAttempts = 0
    private let makeGraph: @MainActor () throws -> any SpeechPlaybackGraph
    private let recoveryDelays: [TimeInterval]
    private let recoverySleep: @MainActor (TimeInterval) async throws -> Void
    private let now: @MainActor () -> TimeInterval
    private var prebufferFrames: Int64 = 1_920
    var hasQueuedPlayback: Bool { !pending.isEmpty }
    var queuedPlaybackSeconds: TimeInterval {
        guard !pending.isEmpty else { return 0 }
        guard graphPlaying, recoveryTask == nil else { return .infinity }
        return Double(max(0, scheduledFrames - confirmedFrames)) / 24_000
    }
    func beginGestureBuffering() { prebufferFrames = 3_840 }
    func finishUtterance() { startPlaybackIfNeeded(force: true) }
    var isStarted: Bool { state.isStarted }
    var isReadyToPlay: Bool { state.isStarted && recoveryTask == nil && graphReady }
    var onPlaybackStarted: (() -> Void)?
    var onUtterancePlaybackStarted: ((String) -> Void)?
    /// Survives interruption/stop: no caller may regenerate/replay a paid answer.
    var receivedAudio: Bool { state.receivedAudio }
    private var graphReady: Bool { graph?.isRunning == true && graph?.outputFormat.isUsable == true }

    init(makeGraph: @escaping @MainActor () throws -> any SpeechPlaybackGraph = { NativeSpeechPlaybackGraph() },
         recoveryDelays: [TimeInterval] = [0.12, 0.25, 0.5, 0.8, 1.2],
         recoverySleep: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000))
         }, now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.makeGraph = makeGraph
        self.recoveryDelays = Array(recoveryDelays.prefix(5))
        self.recoverySleep = recoverySleep
        self.now = now
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.invalidateOutput(for: self.state.generation)
            }
        }
    }
    deinit {
        recoveryTask?.cancel(); captionTimer?.invalidate()
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
    }

    func begin() throws {
        stop()
        let token = state.beginAttempt()
        do { try installGraph(for: token) }
        catch { stop(); throw error }
    }

    func appendPCM(_ data: Data, utterance: String? = nil) {
        guard state.isStarted, !data.isEmpty else { return }
        var bytes = Data()
        if let byte = danglingByte { bytes.append(byte); danglingByte = nil }
        bytes.append(data)
        if bytes.count % 2 != 0 { danglingByte = bytes.removeLast() }
        let frames = bytes.count / 2
        guard frames > 0 else { return }
        // Retain only the still-pending PCM, bounded independently of route retries.
        guard bytes.count <= 8_000_000, pending.reduce(0, { $0 + $1.pcm.count }) <= 8_000_000 - bytes.count,
              scheduledFrames <= Int64.max - Int64(frames) else {
            invalidateOutput(for: state.generation); return
        }
        let token = state.generation
        guard state.acceptBuffer(for: token) else { return }
        if let utterance { captions.enqueue(utterance, atFrame: scheduledFrames) }
        // Small fragments permit fine-grained playback acknowledgements.
        var buffers: [PendingBuffer] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + 960)
            let buffer = PendingBuffer(pcm: bytes.subdata(in: offset..<end), start: scheduledFrames,
                                       earliestPlaybackTime: nil)
            scheduledFrames = buffer.end; buffers.append(buffer); offset = end
        }
        let firstNewBuffer = pending.count
        pending += buffers
        guard recoveryTask == nil else { return }
        guard graphReady else { requestRecovery(for: token); return }
        do {
            for index in firstNewBuffer..<pending.count { try schedule(at: index, for: token) }
            startPlaybackIfNeeded(force: false)
        }
        catch { requestRecovery(for: token, force: true) }
    }

    /// Waits through a bounded local hardware rebuild; completion still requires
    /// the remaining buffers' dataPlayedBack callbacks, not node.isPlaying.
    func finish() async throws {
        let token = state.generation
        guard state.isStarted, state.receivedAudio else {
            throw state.wasInterrupted ? StreamedSpeechError.outputStopped : StreamedSpeechError.empty
        }
        let deadline = Date().addingTimeInterval(45)
        do {
            while !pending.isEmpty || recoveryTask != nil {
                try Task.checkCancellation()
                if state.generation == token && state.wasInterrupted { throw StreamedSpeechError.outputStopped }
                guard state.acceptsCallback(for: token) else { throw CancellationError() }
                if recoveryTask == nil {
                    if graphReady { startPlaybackIfNeeded(force: true) }
                    else { requestRecovery(for: token) }
                }
                guard Date() < deadline else { throw StreamedSpeechError.timeout }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try Task.checkCancellation()
            if state.generation == token && state.wasInterrupted { throw StreamedSpeechError.outputStopped }
            guard state.acceptsCallback(for: token) else { throw CancellationError() }
            stop()
        } catch {
            if state.generation == token { stop() }
            throw error
        }
    }

    func stop() {
        state.stop(); recoveryTask?.cancel(); recoveryTask = nil
        disposeGraph(); clearQueue()
    }

    private func installGraph(for token: UUID) throws {
        let next = try makeGraph()
        graph = next; graphGeneration = UUID(); graphStartFrame = confirmedFrames; graphPlaying = false
        earliestQueueEndTime = nil
        for index in pending.indices { pending[index].earliestPlaybackTime = nil }
        let graphToken = graphGeneration
        next.onConfigurationChange = { [weak self] in
            guard let self, self.graphGeneration == graphToken else { return }
            self.requestRecovery(for: token)
        }
        try next.start()
        guard state.activate(token, format: next.outputFormat, engineRunning: next.isRunning) else {
            throw StreamedSpeechError.format
        }
    }

    private func schedule(at index: Int, for token: UUID) throws {
        let buffer = pending[index]
        guard let graph else { throw StreamedSpeechError.outputStopped }
        let graphToken = graphGeneration
        let queuedAt = now()
        try graph.schedule(buffer.pcm) { [weak self] in
            guard let self, self.state.acceptsCallback(for: token), self.graphGeneration == graphToken else { return }
            self.discardThrough(buffer.end)
            self.publishCaptions(through: buffer.end)
        }
        if graphPlaying { markEarliestPlayback(at: index, queuedAt: queuedAt) }
    }
    private func startPlaybackIfNeeded(force: Bool) {
        guard !graphPlaying, !pending.isEmpty, graphReady,
              force || playbackStarted || scheduledFrames - confirmedFrames >= prebufferFrames else { return }
        for index in pending.indices { markEarliestPlayback(at: index) }
        graph?.play(); graphPlaying = true
        if !playbackStarted { playbackStarted = true; onPlaybackStarted?() }
        startProgressTimerIfNeeded(token: state.generation)
    }

    private func requestRecovery(for token: UUID, force: Bool = false) {
        guard state.acceptsCallback(for: token), recoveryTask == nil else { return }
        // Some configuration notifications leave a usable output running.
        guard force || !graphReady else { return }
        var resume = max(confirmedFrames, renderedFrames)
        if let frame = currentRenderFrame() { resume = max(resume, frame) }
        else if graphPlaying {
            // The hardware reset erased its render position. Scheduling times
            // bound how much could already have played at 24kHz; skip that
            // uncertain prefix instead of replaying any heard speech. Account
            // for network gaps rather than projecting from utterance start.
            let time = now()
            for buffer in pending {
                guard let start = buffer.earliestPlaybackTime, time >= start else { continue }
                let possible = ceil((time - start) * 24_000)
                guard possible.isFinite, possible >= 0 else { continue }
                let count = min(Double(buffer.pcm.count / 2), possible)
                resume = max(resume, buffer.start + Int64(count))
            }
        }
        discardThrough(min(resume, scheduledFrames))
        disposeGraph()
        captionTimer?.invalidate(); captionTimer = nil
        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.rebuildAttempts < self.recoveryDelays.count {
                let delay = self.recoveryDelays[self.rebuildAttempts]
                self.rebuildAttempts += 1
                do {
                    try await self.recoverySleep(delay)
                    try Task.checkCancellation()
                    guard self.state.acceptsCallback(for: token) else { return }
                    try self.installGraph(for: token)
                    for index in self.pending.indices { try self.schedule(at: index, for: token) }
                    self.recoveryTask = nil
                    self.startPlaybackIfNeeded(force: self.playbackStarted)
                    return
                } catch is CancellationError { return }
                catch {
                    guard self.state.acceptsCallback(for: token) else { return }
                    self.disposeGraph()
                }
            }
            self.recoveryTask = nil
            self.invalidateOutput(for: token)
        }
    }

    private func currentRenderFrame() -> Int64? {
        guard let local = graph?.renderedSourceFrames, local >= 0,
              local <= Int64.max - graphStartFrame else { return nil }
        return min(scheduledFrames, graphStartFrame + local)
    }
    private func markEarliestPlayback(at index: Int, queuedAt: TimeInterval? = nil) {
        guard pending[index].earliestPlaybackTime == nil else { return }
        let time = queuedAt ?? now()
        let start = max(earliestQueueEndTime ?? time, time)
        pending[index].earliestPlaybackTime = start
        earliestQueueEndTime = start + Double(pending[index].pcm.count / 2) / 24_000
    }
    private func discardThrough(_ frame: Int64) {
        confirmedFrames = min(scheduledFrames, max(confirmedFrames, frame))
        pending.removeAll { $0.end <= confirmedFrames }
        if !pending.isEmpty, pending[0].start < confirmedFrames {
            let frames = confirmedFrames - pending[0].start
            pending[0].pcm.removeFirst(Int(frames) * 2); pending[0].start = confirmedFrames
            if let time = pending[0].earliestPlaybackTime { pending[0].earliestPlaybackTime = time + Double(frames) / 24_000 }
        }
    }
    private func invalidateOutput(for token: UUID) {
        guard state.invalidate(for: token) else { return }
        recoveryTask?.cancel(); recoveryTask = nil
        disposeGraph(); clearQueue()
    }
    private func disposeGraph() {
        graphGeneration = UUID()
        let old = graph; graph = nil; graphPlaying = false
        earliestQueueEndTime = nil
        old?.stop()
    }
    private func clearQueue() {
        captionTimer?.invalidate(); captionTimer = nil
        prebufferFrames = 1_920
        pending = []; scheduledFrames = 0; confirmedFrames = 0; renderedFrames = 0
        captions = SpeechCaptionSchedule(); playbackStarted = false
        danglingByte = nil; rebuildAttempts = 0
        onPlaybackStarted = nil; onUtterancePlaybackStarted = nil
    }
    private func startProgressTimerIfNeeded(token: UUID) {
        guard captionTimer == nil else { return }
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.acceptsCallback(for: token), self.graphPlaying,
                      let frame = self.currentRenderFrame() else { return }
                self.renderedFrames = max(self.renderedFrames, frame)
                self.publishCaptions(through: frame)
            }
        }
        captionTimer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func publishCaptions(through frame: Int64) {
        for caption in captions.takeReady(throughFrame: frame) { onUtterancePlaybackStarted?(caption) }
    }

    /// Explicit local hardware check: a quiet synthetic tone, one owned engine
    /// restart, real playback completion. Never changes a system audio device.
    static func runNativeRouteRecoveryCheck() async -> [String: Any] {
        var graphs: [NativeSpeechPlaybackGraph] = []
        let output = StreamedSpeechPlayer(makeGraph: {
            let graph = NativeSpeechPlaybackGraph(); graphs.append(graph); return graph
        })
        defer { output.stop() }
        var report: [String: Any] = ["passed": false, "networkUsed": false,
            "microphoneUsed": false, "systemDevicesChanged": false, "receivedPCM": false]
        do {
            try output.begin()
            var pcm = Data()
            for frame in 0..<16_800 { // 700 ms, approximately -46 dBFS.
                let sample = Int16(sin(Double(frame) * 2 * .pi * 330 / 24_000) * 160)
                let bits = UInt16(bitPattern: sample)
                pcm.append(UInt8(truncatingIfNeeded: bits)); pcm.append(UInt8(truncatingIfNeeded: bits >> 8))
            }
            output.appendPCM(pcm)
            try await Task.sleep(nanoseconds: 80_000_000)
            graphs.first?.stopOwnedOutputForCheck()
            try await output.finish()
            report["graphsCreated"] = graphs.count
            report["receivedPCM"] = output.receivedAudio
            report["passed"] = graphs.count == 2 && output.receivedAudio
            report["outcome"] = graphs.count == 2 ? "native_output_recovered_and_remaining_PCM_played" : "rebuild_not_verified"
        } catch {
            report["graphsCreated"] = graphs.count
            report["outcome"] = "native_output_unavailable_or_interrupted"
            report["errorCode"] = (error as NSError).code
        }
        return report
    }
}

/// Source PCM frame offsets, independent of hardware render rates. There are
/// at most two labels per spoken operation; repeated PCM chunks add no labels.
struct SpeechCaptionSchedule {
    private var pending: [(frame: Int64, text: String)] = []
    private var lastText: String?
    private var labels = 0
    var isEmpty: Bool { pending.isEmpty }
    mutating func enqueue(_ text: String, atFrame frame: Int64) {
        guard !text.isEmpty, text != lastText, labels < 2 else { return }
        pending.append((max(0, frame), String(text.prefix(320))))
        lastText = text
        labels += 1
    }
    mutating func takeReady(throughFrame frame: Int64) -> [String] {
        var result: [String] = []
        while let first = pending.first, first.frame <= frame {
            result.append(first.text)
            pending.removeFirst()
        }
        return result
    }
}

/// The exact hardware format guard used before graph preparation/start.
struct SpeechOutputFormat: Equatable {
    let sampleRate: Double
    let channels: UInt32
    init(sampleRate: Double, channels: UInt32) { self.sampleRate = sampleRate; self.channels = channels }
    init(_ format: AVAudioFormat) { self.init(sampleRate: format.sampleRate, channels: format.channelCount) }
    var isUsable: Bool { sampleRate.isFinite && sampleRate > 0 && channels > 0 }
}

/// Stream-lifetime policy, independent of audio hardware. Generation checks
/// reject late device notifications and buffer completions after a new begin.
struct SpeechOutputState {
    private(set) var generation = UUID()
    private(set) var isStarted = false
    private(set) var receivedAudio = false
    private(set) var wasInterrupted = false

    mutating func beginAttempt() -> UUID {
        generation = UUID()
        isStarted = false
        receivedAudio = false
        wasInterrupted = false
        return generation
    }
    mutating func activate(_ token: UUID, format: SpeechOutputFormat, engineRunning: Bool) -> Bool {
        guard generation == token, !wasInterrupted, format.isUsable, engineRunning else { return false }
        isStarted = true
        return true
    }
    mutating func acceptBuffer(for token: UUID) -> Bool {
        guard acceptsCallback(for: token) else { return false }
        receivedAudio = true
        return true
    }
    func acceptsCallback(for token: UUID) -> Bool { generation == token && isStarted }
    mutating func invalidate(for token: UUID) -> Bool {
        guard acceptsCallback(for: token) else { return false }
        isStarted = false
        wasInterrupted = true
        return true
    }
    mutating func stop() {
        generation = UUID()
        isStarted = false
        wasInterrupted = false
    }
}

enum StreamedSpeechError: LocalizedError {
    case format, empty, timeout, outputStopped
    var errorDescription: String? {
        switch self {
        case .format: return "The audio output isn't ready."
        case .empty: return "OpenAI returned no audio."
        case .timeout: return "Audio playback timed out."
        case .outputStopped: return "The audio output changed or disconnected."
        }
    }
}
