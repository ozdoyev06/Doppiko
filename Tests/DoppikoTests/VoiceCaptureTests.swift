import Foundation
import XCTest
@testable import Doppiko

final class VoiceCaptureTests: XCTestCase {
    @MainActor
    func testManualRecordingUsesUnboundedRecorderAndWaitsPastThirtySeconds() async throws {
        let (capture, backend) = makeCapture()
        var limits = 0
        capture.onLimitReached = { limits += 1 }
        defer { capture.cancel() }
        try await capture.start()
        XCTAssertEqual(backend.manualStarts, 1)
        XCTAssertTrue(backend.timedStarts.isEmpty)
        for seconds in [30.0, 60, 180] {
            backend.currentTime = seconds
            capture.updateMeter()
            XCTAssertTrue(capture.isRecording)
            XCTAssertEqual(capture.elapsed, seconds)
            XCTAssertEqual(limits, 0, "A held recording must not submit a partial command")
        }
    }

    @MainActor
    func testExplicitStopReturnsWholeLongRecordingAndDeletesTemporaryFile() async throws {
        let (capture, backend) = makeCapture()
        try await capture.start(autoFinish: false)
        backend.currentTime = 180
        capture.updateMeter()
        let file = try XCTUnwrap(backend.url)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let recording = try capture.stop()
        XCTAssertEqual(recording.duration, 180)
        XCTAssertEqual(recording.data, backend.audioData)
        XCTAssertEqual(recording.fileName, "voice.m4a")
        XCTAssertFalse(capture.isRecording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(backend.stops, 1)
    }

    @MainActor
    func testOnlyExplicitTimedModeCanNotifyAtThirtySeconds() async throws {
        let (capture, backend) = makeCapture()
        var limits = 0
        capture.onLimitReached = { limits += 1 }
        defer { capture.cancel() }
        try await capture.start(autoFinish: true)
        XCTAssertEqual(backend.manualStarts, 0)
        XCTAssertEqual(backend.timedStarts, [VoiceCapture.timedMaximumDuration])
        backend.currentTime = 10
        capture.updateMeter()
        XCTAssertEqual(limits, 0)
        backend.currentTime = 30
        capture.updateMeter()
        capture.updateMeter()
        backend.finish(successfully: true)
        XCTAssertEqual(limits, 1, "Meter and native completion must not submit twice")
    }

    @MainActor
    func testUnexpectedSuccessfulManualCompletionNeverSubmitsPartialRecording() async throws {
        let (capture, backend) = makeCapture()
        var limits = 0
        var failures: [String] = []
        capture.onLimitReached = { limits += 1 }
        capture.onFailure = { failures.append($0) }
        try await capture.start(autoFinish: false)
        let file = try XCTUnwrap(backend.url)
        backend.currentTime = 180
        backend.finish(successfully: true)
        XCTAssertEqual(limits, 0)
        XCTAssertEqual(failures, [VoiceCaptureError.interrupted.localizedDescription])
        XCTAssertFalse(capture.isRecording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertThrowsError(try capture.stop())
    }

    @MainActor
    func testPrematureTimedCompletionAndEncodingFailureAreNotAutoSubmitEvents() async throws {
        for encodingFailure in [false, true] {
            let (capture, backend) = makeCapture()
            var limits = 0
            var failures = 0
            capture.onLimitReached = { limits += 1 }
            capture.onFailure = { _ in failures += 1 }
            try await capture.start(autoFinish: true)
            backend.currentTime = 12
            if encodingFailure { backend.onEncodingError?() }
            else { backend.finish(successfully: true) }
            XCTAssertEqual(limits, 0)
            XCTAssertEqual(failures, 1)
            XCTAssertFalse(capture.isRecording)
        }
    }

    @MainActor
    func testCallbacksFromCancelledGenerationCannotStopANewRecording() async throws {
        let (capture, backend) = makeCapture()
        var limits = 0
        var failures = 0
        capture.onLimitReached = { limits += 1 }
        capture.onFailure = { _ in failures += 1 }
        try await capture.start(autoFinish: true)
        let oldFinish = try XCTUnwrap(backend.onFinish)
        let oldEncodingError = try XCTUnwrap(backend.onEncodingError)
        let firstFile = try XCTUnwrap(backend.url)
        capture.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstFile.path))
        try await capture.start(autoFinish: false)
        defer { capture.cancel() }
        backend.currentTime = 35
        oldFinish(true)
        oldEncodingError()
        capture.updateMeter()
        XCTAssertTrue(capture.isRecording)
        XCTAssertEqual(capture.elapsed, 35)
        XCTAssertEqual(limits, 0)
        XCTAssertEqual(failures, 0)
    }

    @MainActor
    func testAppModelForwardsManualModeAndDoesNotProcessBeforeRelease() async throws {
        let (capture, backend) = makeCapture()
        let client = OpenAIClient(keyProvider: { nil })
        let model = AppModel(persistenceEnabled: false, networkEnabled: true, client: client,
                             voiceCapture: capture)
        model.soundEnabled = false
        model.computerEnabled = false
        model.screenEnabled = false
        model.decisionsEnabled = false
        let initialMessages = model.messages
        defer { model.stop() }
        model.startListening(autoFinish: false, showConversation: false)
        for _ in 0..<100 where !capture.isRecording { await Task.yield() }
        XCTAssertTrue(capture.isRecording)
        XCTAssertEqual(backend.manualStarts, 1)
        XCTAssertTrue(backend.timedStarts.isEmpty)
        for seconds in [30.0, 60, 180] {
            backend.currentTime = seconds
            capture.updateMeter()
            await Task.yield()
            XCTAssertEqual(model.mode, .listening)
            XCTAssertTrue(capture.isRecording)
            XCTAssertEqual(model.messages, initialMessages)
            XCTAssertNil(model.lastError)
        }
    }

    @MainActor
    private func makeCapture() -> (VoiceCapture, FixtureVoiceRecorder) {
        let backend = FixtureVoiceRecorder()
        let capture = VoiceCapture(recorderFactory: { url in
            try backend.open(url)
            return backend
        }, permissionProvider: { true })
        return (capture, backend)
    }
}

/// Records method selection and exposes an advanceable clock. Its audio file
/// contains fixture bytes only; these tests never open an input device.
@MainActor
private final class FixtureVoiceRecorder: VoiceRecorderBackend {
    var currentTime: TimeInterval = 0
    var isRecording = false
    var onFinish: ((Bool) -> Void)?
    var onEncodingError: (() -> Void)?
    var manualStarts = 0
    var timedStarts: [TimeInterval] = []
    var stops = 0
    var url: URL?
    let audioData = Data(repeating: 0x5a, count: 256)

    func open(_ url: URL) throws {
        self.url = url
        currentTime = 0
        try audioData.write(to: url)
    }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { manualStarts += 1; isRecording = true; return true }
    func record(forDuration duration: TimeInterval) -> Bool {
        timedStarts.append(duration); isRecording = true; return true
    }
    func stop() { stops += 1; isRecording = false }
    func updateMeters() { }
    func averagePower(forChannel channel: Int) -> Float { -20 }
    func finish(successfully: Bool) { isRecording = false; onFinish?(successfully) }
}
