import Foundation
import AVFoundation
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
    func testDiskFullDuringEncodingIsActionableAndDeletesTheRecording() async throws {
        let (capture, backend) = makeCapture()
        var failures: [String] = []
        capture.onFailure = { failures.append($0) }
        try await capture.start()
        let file = try XCTUnwrap(backend.url)
        backend.encodingFailure = NSError(domain: AVFoundationErrorDomain, code: -11800,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 28)])
        backend.onEncodingError?()
        XCTAssertEqual(failures, [VoiceCaptureError.storageUnavailable.localizedDescription])
        XCTAssertEqual(capture.startupDiagnostic["recordingFailure"] as? String, "storage")
        XCTAssertEqual(capture.startupDiagnostic["errorCode"] as? Int, 28)
        XCTAssertFalse(capture.isRecording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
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
    var encodingFailure: NSError?
    var manualStarts = 0
    var timedStarts: [TimeInterval] = []
    var preparations = 0
    var prepareResult = true
    var onPrepare: (() -> Void)?
    var recordResult = true
    var stops = 0
    var url: URL?
    let audioData = Data(repeating: 0x5a, count: 256)

    func open(_ url: URL) throws {
        self.url = url
        currentTime = 0
        try audioData.write(to: url)
    }
    func prepareToRecord() -> Bool { preparations += 1; onPrepare?(); return prepareResult }
    func record() -> Bool { manualStarts += 1; isRecording = recordResult; return recordResult }
    func record(forDuration duration: TimeInterval) -> Bool {
        timedStarts.append(duration); isRecording = recordResult; return recordResult
    }
    func stop() { stops += 1; isRecording = false }
    func updateMeters() { }
    func averagePower(forChannel channel: Int) -> Float { -20 }
    func finish(successfully: Bool) { isRecording = false; onFinish?(successfully) }
}

final class VoiceCaptureStartupTests: XCTestCase {
    @MainActor
    func testPrepareFailureReleasesFirstBackendAndFreshRetryRecordsWithoutDurationLimit() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder()
        first.prepareResult = false
        let factory = StartupRecorderFactory([first, second])
        let capture = factory.capture()
        defer { capture.cancel() }
        try await capture.start()
        XCTAssertEqual(factory.urls.count, 2)
        XCTAssertNotEqual(factory.urls[0], factory.urls[1])
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(first.manualStarts, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: factory.urls[0].path))
        XCTAssertEqual(second.manualStarts, 1)
        XCTAssertTrue(second.timedStarts.isEmpty)
        second.currentTime = 180
        capture.updateMeter()
        XCTAssertTrue(capture.isRecording)
        XCTAssertEqual(capture.startupDiagnostic["stage"] as? String, "completed")
        XCTAssertEqual(capture.startupDiagnostic["attempt"] as? Int, 2)
        XCTAssertNil(capture.startupDiagnostic["errorDomain"])
        XCTAssertNil(capture.error)
    }

    @MainActor
    func testRecordFailureRetriesWithFreshBackendAndKeepsExplicitTimedMode() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder()
        first.recordResult = false
        let factory = StartupRecorderFactory([first, second])
        let capture = factory.capture()
        defer { capture.cancel() }
        try await capture.start(autoFinish: true)
        XCTAssertEqual(factory.urls.count, 2)
        XCTAssertEqual(first.stops, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: factory.urls[0].path))
        XCTAssertEqual(second.timedStarts, [VoiceCapture.timedMaximumDuration])
        XCTAssertEqual(second.manualStarts, 0)
        XCTAssertTrue(capture.isRecording)
    }

    @MainActor
    func testTwoAACFailuresFallBackToPCMAndReturnTheMatchingUploadFileName() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder(), fallback = FixtureVoiceRecorder()
        first.prepareResult = false
        second.recordResult = false
        let factory = StartupRecorderFactory([first, second, fallback])
        let capture = factory.capture()
        defer { capture.cancel() }
        try await capture.start()
        XCTAssertEqual(factory.urls.map(\.pathExtension), ["m4a", "m4a", "wav"])
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(second.stops, 1)
        XCTAssertEqual(fallback.manualStarts, 1)
        XCTAssertTrue(fallback.timedStarts.isEmpty)
        XCTAssertEqual(capture.startupDiagnostic["stage"] as? String, "completed")
        XCTAssertEqual(capture.startupDiagnostic["attempt"] as? Int, 3)
        XCTAssertEqual(capture.startupDiagnostic["format"] as? String, "wav")
        fallback.currentTime = 1
        let recording = try capture.stop()
        XCTAssertEqual(recording.fileName, "voice.wav")
        XCTAssertEqual(recording.data, fallback.audioData)
        XCTAssertTrue(factory.urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testPersistentRecordFailureStopsAfterPCMFallbackAndDeletesAllThreeFiles() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder(), fallback = FixtureVoiceRecorder()
        first.recordResult = false
        second.recordResult = false
        fallback.recordResult = false
        let factory = StartupRecorderFactory([first, second, fallback])
        let capture = factory.capture()
        do { try await capture.start(); XCTFail("Expected recorder startup failure") }
        catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.unavailable.localizedDescription) }
        XCTAssertEqual(factory.urls.map(\.pathExtension), ["m4a", "m4a", "wav"])
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(second.stops, 1)
        XCTAssertEqual(fallback.stops, 1)
        XCTAssertTrue(factory.urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertFalse(capture.isRecording)
        XCTAssertEqual(capture.startupDiagnostic["stage"] as? String, "record")
        XCTAssertEqual(capture.startupDiagnostic["attempt"] as? Int, 3)
        XCTAssertEqual(capture.startupDiagnostic["errorCode"] as? Int, 2)
    }

    @MainActor
    func testCancellationAfterSecondAACFailureNeverConstructsPCMFallback() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder(), fallback = FixtureVoiceRecorder()
        first.recordResult = false
        second.prepareResult = false
        let factory = StartupRecorderFactory([first, second, fallback])
        let capture = factory.capture()
        second.onPrepare = { [weak capture] in capture?.cancel() }
        do { try await capture.start(); XCTFail("Expected cancelled generation before PCM fallback") }
        catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.cancelled.localizedDescription) }
        XCTAssertEqual(factory.urls.map(\.pathExtension), ["m4a", "m4a"])
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(second.stops, 1)
        XCTAssertEqual(fallback.preparations, 0)
        XCTAssertEqual(fallback.manualStarts, 0)
        XCTAssertFalse(capture.isRecording)
        XCTAssertTrue(factory.urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    func testPCMSettingsUseTheCurrentInputRateAndAStandardUncompressedWAVEncoding() throws {
        let url = URL(fileURLWithPath: "/unused/voice.wav")
        let settings = VoiceRecorderSettings.settings(for: url, inputSampleRate: 44_100)
        XCTAssertEqual(settings[AVFormatIDKey] as? UInt32, kAudioFormatLinearPCM)
        XCTAssertEqual(settings[AVSampleRateKey] as? Double, 44_100)
        XCTAssertEqual(settings[AVNumberOfChannelsKey] as? Int, 1)
        XCTAssertEqual(settings[AVLinearPCMBitDepthKey] as? Int, 16)
        XCTAssertEqual(settings[AVLinearPCMIsFloatKey] as? Bool, false)
        XCTAssertEqual(settings[AVLinearPCMIsBigEndianKey] as? Bool, false)
        XCTAssertEqual(settings[AVLinearPCMIsNonInterleaved] as? Bool, false)
        XCTAssertNil(settings[AVEncoderBitRateKey], "The recovery format must not reuse the AAC encoder")
        for rate in [0.0, -1, Double.nan, Double.infinity] {
            XCTAssertEqual(VoiceRecorderSettings.settings(for: url, inputSampleRate: rate)[AVSampleRateKey] as? Double, 48_000)
        }
        let normal = VoiceRecorderSettings.settings(for: URL(fileURLWithPath: "/unused/voice.m4a"), inputSampleRate: 48_000)
        XCTAssertEqual(normal[AVFormatIDKey] as? UInt32, kAudioFormatMPEG4AAC)
        XCTAssertEqual(normal[AVSampleRateKey] as? Double, 24_000)
        XCTAssertEqual(normal[AVEncoderBitRateKey] as? Int, 64_000)
        XCTAssertEqual(normal[AVEncoderAudioQualityKey] as? Int, AVAudioQuality.high.rawValue)
    }

    @MainActor
    func testPermissionDenialNeverConstructsOrRetriesARecorder() async throws {
        var calls = 0
        let capture = VoiceCapture(recorderFactory: { _ in
            calls += 1
            return FixtureVoiceRecorder()
        }, permissionProvider: { false })
        do { try await capture.start(); XCTFail("Expected denied permission") }
        catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.denied.localizedDescription) }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(capture.startupDiagnostic["stage"] as? String, "permission")
        XCTAssertFalse(capture.isRecording)
    }

    @MainActor
    func testStorageFailuresIncludingNestedENOSPCCannotBeMisreportedOrRetried() async throws {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 28)
        let errors = [posix, NSError(domain: NSCocoaErrorDomain, code: 640),
                      NSError(domain: "AVFoundationErrorDomain", code: -11800,
                              userInfo: [NSUnderlyingErrorKey: posix])]
        for failure in errors {
            var urls: [URL] = []
            let capture = VoiceCapture(recorderFactory: { url in
                urls.append(url)
                try Data(repeating: 0, count: 32).write(to: url)
                throw failure
            }, permissionProvider: { true })
            do { try await capture.start(); XCTFail("Expected a storage-specific error") }
            catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.storageUnavailable.localizedDescription) }
            XCTAssertEqual(urls.count, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(urls.first).path))
            XCTAssertEqual(capture.startupDiagnostic["stage"] as? String, "create")
            XCTAssertEqual(capture.startupDiagnostic["attempt"] as? Int, 1)
            XCTAssertTrue([28, 640].contains(capture.startupDiagnostic["errorCode"] as? Int ?? 0))
            XCTAssertFalse(capture.isRecording)
        }
    }

    @MainActor
    func testStorageFailureOnSecondAACAttemptDoesNotProceedToWAV() async throws {
        let first = FixtureVoiceRecorder()
        first.prepareResult = false
        var urls: [URL] = []
        let capture = VoiceCapture(recorderFactory: { url in
            urls.append(url)
            if urls.count == 1 { try first.open(url); return first }
            try Data(repeating: 0, count: 32).write(to: url)
            throw NSError(domain: NSPOSIXErrorDomain, code: 28)
        }, permissionProvider: { true })
        do { try await capture.start(); XCTFail("Expected storage failure before PCM fallback") }
        catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.storageUnavailable.localizedDescription) }
        XCTAssertEqual(urls.map(\.pathExtension), ["m4a", "m4a"])
        XCTAssertTrue(urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(capture.startupDiagnostic["attempt"] as? Int, 2)
        XCTAssertEqual(capture.startupDiagnostic["errorCode"] as? Int, 28)
        XCTAssertFalse(capture.isRecording)
    }

    @MainActor
    func testNonStorageConstructionFailurePreservesSystemCodeWithoutLeakingErrorUserInfo() async throws {
        var calls = 0
        let failure = NSError(domain: NSOSStatusErrorDomain, code: -50,
                              userInfo: [NSLocalizedDescriptionKey: "/private/voice-test-path SECRET", "audio": Data([1, 2, 3])])
        let capture = VoiceCapture(recorderFactory: { _ in calls += 1; throw failure }, permissionProvider: { true })
        do { try await capture.start(); XCTFail("Expected startup failure") }
        catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.unavailable.localizedDescription) }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(capture.startupDiagnostic["errorDomain"] as? String, NSOSStatusErrorDomain)
        XCTAssertEqual(capture.startupDiagnostic["errorCode"] as? Int, -50)
        let json = try JSONSerialization.data(withJSONObject: capture.startupDiagnostic)
        let text = String(decoding: json, as: UTF8.self)
        XCTAssertFalse(text.contains("SECRET"))
        XCTAssertFalse(text.contains("private"))
        XCTAssertFalse(text.contains("audio"))
    }

    @MainActor
    func testCancelDuringRetryCannotStartTheSecondRecorderLater() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder()
        first.prepareResult = false
        let factory = StartupRecorderFactory([first, second])
        let capture = factory.capture()
        let startup = Task { try await capture.start() }
        for _ in 0..<100 where factory.urls.isEmpty { await Task.yield() }
        XCTAssertEqual(factory.urls.count, 1)
        capture.cancel()
        do { try await startup.value; XCTFail("Expected cancelled generation") }
        catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.cancelled.localizedDescription) }
        XCTAssertEqual(factory.urls.count, 1)
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(second.manualStarts, 0)
        XCTAssertFalse(capture.isRecording)
        XCTAssertTrue(factory.urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testTaskCancellationDuringRetryDisposesFailureAndDoesNotOpenMicrophoneAgain() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder()
        first.recordResult = false
        let factory = StartupRecorderFactory([first, second])
        let capture = factory.capture()
        let startup = Task { try await capture.start() }
        for _ in 0..<100 where factory.urls.isEmpty { await Task.yield() }
        XCTAssertEqual(factory.urls.count, 1)
        startup.cancel()
        do { try await startup.value; XCTFail("Expected task cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(factory.urls.count, 1)
        XCTAssertEqual(first.stops, 1)
        XCTAssertEqual(second.manualStarts, 0)
        XCTAssertFalse(capture.isRecording)
        XCTAssertEqual(capture.startupDiagnostic["stage"] as? String, "cancelled")
        XCTAssertTrue(factory.urls.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @MainActor
    func testOldRetryCannotStopOrOverwriteANewSuccessfulRecording() async throws {
        let first = FixtureVoiceRecorder(), second = FixtureVoiceRecorder()
        first.prepareResult = false
        let factory = StartupRecorderFactory([first, second])
        let capture = factory.capture()
        defer { capture.cancel() }
        let oldStartup = Task { try await capture.start() }
        for _ in 0..<100 where factory.urls.isEmpty { await Task.yield() }
        XCTAssertEqual(factory.urls.count, 1)
        try await capture.start()
        do { try await oldStartup.value; XCTFail("Expected old startup generation to be cancelled") }
        catch { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.cancelled.localizedDescription) }
        XCTAssertEqual(factory.urls.count, 2)
        XCTAssertEqual(second.manualStarts, 1)
        XCTAssertEqual(second.stops, 0)
        XCTAssertTrue(capture.isRecording)
        XCTAssertEqual(capture.startupDiagnostic["stage"] as? String, "completed")
        XCTAssertEqual(capture.startupDiagnostic["attempt"] as? Int, 1)
        XCTAssertNil(capture.error)
    }

    @MainActor
    func testReleaseOrTaskCancellationWhilePermissionIsPendingNeverCreatesARecorder() async throws {
        for cancelTask in [false, true] {
            var reply: CheckedContinuation<Bool, Never>?
            var calls = 0
            let capture = VoiceCapture(recorderFactory: { _ in calls += 1; return FixtureVoiceRecorder() },
                                       permissionProvider: { await withCheckedContinuation { reply = $0 } })
            let startup = Task { try await capture.start() }
            for _ in 0..<100 where reply == nil { await Task.yield() }
            let permission = try XCTUnwrap(reply)
            if cancelTask { startup.cancel() } else { capture.cancel() }
            permission.resume(returning: true)
            do { try await startup.value; XCTFail("Expected cancellation before recorder construction") }
            catch {
                if cancelTask { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error.localizedDescription, VoiceCaptureError.cancelled.localizedDescription) }
            }
            XCTAssertEqual(calls, 0)
            XCTAssertFalse(capture.isRecording)
        }
    }
}

@MainActor
private final class StartupRecorderFactory {
    private let backends: [FixtureVoiceRecorder]
    private(set) var urls: [URL] = []

    init(_ backends: [FixtureVoiceRecorder]) { self.backends = backends }

    func capture() -> VoiceCapture {
        VoiceCapture(recorderFactory: { [self] url in
            let index = urls.count
            urls.append(url)
            guard index < backends.count else {
                throw NSError(domain: "Doppiko.TestUnexpectedRetry", code: 1)
            }
            let backend = backends[index]
            try backend.open(url)
            return backend
        }, permissionProvider: { true })
    }
}
