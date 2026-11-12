import AppKit
import AVFoundation
import CoreAudio
import Foundation

/// Explicit local recording check. No client, transcription, playback or
/// screenshots. VoiceCapture deletes each short recording on stop/cancel.
@MainActor
enum MicrophoneSmoke {
    static func run() async -> Int32 {
        let capture = VoiceCapture()
        defer { capture.cancel() }
        var report: [String: Any] = ["microphoneAuthorized": DesktopPermissions.microphoneGranted,
            "screenLocked": DesktopPermissions.screenLocked, "networkUsed": false,
            "audioRetained": false, "passed": false]
        report.merge(inputStatus()) { _, new in new }
        var takes: [[String: Any]] = []
        if DesktopPermissions.microphoneGranted && !DesktopPermissions.screenLocked {
            // Exercise the output-to-input transition used by a new voice
            // command. No PCM is scheduled and no audible sound is played.
            let output = StreamedSpeechPlayer()
            do {
                try output.begin()
                report["silentOutputWarmupPassed"] = output.isReadyToPlay
            } catch {
                report["silentOutputWarmupPassed"] = false
                report["outputErrorCode"] = (error as NSError).code
            }
            output.stop()
            for index in 1...3 {
                do {
                    try await capture.start(autoFinish: false)
                    try await Task.sleep(for: .milliseconds(700))
                    capture.updateMeter()
                    let recording = try capture.stop()
                    takes.append(["take": index, "passed": recording.duration >= 0.25 && recording.data.count >= 128,
                                  "durationSeconds": recording.duration, "bytes": recording.data.count,
                                  "startup": capture.startupDiagnostic])
                } catch {
                    capture.cancel()
                    takes.append(["take": index, "passed": false, "startup": capture.startupDiagnostic,
                                  "errorCode": (error as NSError).code])
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let passed = takes.count == 3 && takes.allSatisfy { $0["passed"] as? Bool == true }
        report["takes"] = takes
        report["passed"] = passed
        if let storage = try? FileManager.default.attributesOfFileSystem(forPath: NSTemporaryDirectory()),
           let free = storage[.systemFreeSize] as? NSNumber { report["temporaryVolumeFreeBytes"] = free.int64Value }
        do {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Doppiko/Diagnostics", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let url = base.appendingPathComponent("microphone-check.json")
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { report["diagnosticWriteFailed"] = true }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print("MICROPHONE_CHECK " + text) }
        return passed ? 0 : 1
    }

    private static func inputStatus() -> [String: Any] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device: AudioDeviceID = 0, size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        var result: [String: Any] = ["defaultInputAvailable": status == noErr && device != kAudioObjectUnknown,
                                     "inputDeviceStatus": status]
        guard status == noErr && device != kAudioObjectUnknown else { return result }
        address.mSelector = kAudioDevicePropertyDeviceIsAlive
        var alive: UInt32 = 0; size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == noErr { result["inputDeviceAlive"] = alive != 0 }
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        var rate: Double = 0; size = UInt32(MemoryLayout<Double>.size)
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr { result["inputSampleRate"] = rate }
        return result
    }
}
