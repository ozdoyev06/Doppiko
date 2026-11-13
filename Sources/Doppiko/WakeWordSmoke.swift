import AppKit
import Foundation

/// Explicit, user-driven LOCAL input check. It never creates AppModel or an
/// OpenAI client. Audio stays in RAM and is discarded after WAV validation.
@MainActor
enum WakeWordSmoke {
    static func run() async -> Int32 {
        var report: [String: Any] = ["passed": false, "networkUsed": false, "apiRequests": 0,
            "audioRetained": false, "historyWritten": false, "screenCaptured": false,
            "permissionRequested": false, "quietCount": 0, "commandCount": 0, "wakeCount": 0]
        guard DesktopPermissions.microphoneGranted else {
            report["reason"] = "microphone_permission_missing"; return finish(report)
        }
        guard !DesktopPermissions.screenLocked else {
            report["reason"] = "screen_locked"; return finish(report)
        }
        // Exclude the production GUI and its paid onCommand handler for this
        // entire check. The launch helper also sees this lock and stays idle.
        let inputGuard: GUIInstanceGuard
        do {
            guard let acquired = try GUIInstanceGuard.acquire() else {
                report["reason"] = "close_existing_doppiko_first"; return finish(report)
            }
            inputGuard = acquired
        } catch {
            report["reason"] = "input_lock_unavailable"; return finish(report)
        }
        defer { withExtendedLifetime(inputGuard) {} }

        // Keep this explicitly requested, bounded test visible. Manual locking
        // still cancels it; no sleep/lock preference is changed.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
            reason: "Doppiko local microphone verification")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let russian = Locale.preferredLanguages.first?.hasPrefix("ru") == true
        func t(_ en: String, _ ru: String) -> String { russian ? ru : en }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 230),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Doppiko · Local wake check"
        panel.isReleasedWhenClosed = false; panel.hasShadow = true
        panel.backgroundColor = NSColor(calibratedWhite: 0.055, alpha: 1)
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let heading = NSTextField(labelWithString: t("A local microphone check.", "Локальная проверка микрофона."))
        heading.font = .systemFont(ofSize: 19, weight: .medium)
        heading.frame = NSRect(x: 26, y: 166, width: 448, height: 30)
        let instruction = NSTextField(wrappingLabelWithString: t("Preparing local recognition…", "Готовлю локальное распознавание…"))
        instruction.font = .systemFont(ofSize: 15)
        instruction.frame = NSRect(x: 26, y: 76, width: 448, height: 78)
        let footer = NSTextField(wrappingLabelWithString: t("No OpenAI. No saved audio. Close this window to cancel.",
            "Без OpenAI и сохранения звука. Закройте окно для отмены."))
        footer.font = .systemFont(ofSize: 11); footer.textColor = .secondaryLabelColor
        footer.frame = NSRect(x: 26, y: 20, width: 448, height: 42)
        panel.contentView?.addSubview(heading); panel.contentView?.addSubview(instruction); panel.contentView?.addSubview(footer)
        var cancelled = false, phase = "wake_only", failed = false
        var quietCount = 0, commandCount = 0, wakeCount = 0
        var wavMetadata: [[String: Any]] = []
        let delegate = WakeSmokeWindowDelegate { cancelled = true }
        panel.delegate = delegate
        let listener = WakeWordListener()
        var restart: Task<Void, Never>?
        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { cancelled = true; return nil }
            return event
        }
        defer {
            restart?.cancel(); listener.stop()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            panel.delegate = nil; panel.orderOut(nil); panel.close()
            withExtendedLifetime(delegate) {}
        }
        @MainActor func instructionForPhase() {
            instruction.stringValue = phase == "wake_only"
                ? t("1. Say “Doppiko” once, then remain quiet.\nWait for the next instruction.",
                    "1. Скажите «Доппико» один раз и помолчите.\nДождитесь следующего шага.")
                : t("2. Say “Doppiko”, then “this is a local test”.\nStop speaking and wait for the pause.",
                    "2. Скажите «Доппико», затем «это локальная проверка».\nПомолчите после команды.")
        }
        listener.onWake = {
            wakeCount += 1
            instruction.stringValue = phase == "wake_only"
                ? t("Name detected. Stay quiet…", "Имя распознано. Помолчите…")
                : t("Listening. Say your test phrase, then pause.", "Слушаю. Скажите тестовую фразу и помолчите.")
        }
        listener.onAudioReady = { report["microphoneReady"] = true }
        listener.onSilence = {
            quietCount += 1
            guard phase == "wake_only" || phase == "command" else { return }
            phase = "command"
            instruction.stringValue = t("First check passed. Preparing the second…", "Первая проверка пройдена. Готовлю вторую…")
            restart = Task { @MainActor in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    try Task.checkCancellation()
                    guard !cancelled, !failed else { return }
                    try await listener.start(locale: Locale(identifier: Locale.preferredLanguages.first ?? "en-US"))
                    report["backend"] = listener.backend?.rawValue ?? "none"
                    instructionForPhase()
                } catch is CancellationError { }
                catch {
                    failed = true; report["reason"] = "local_restart_failed"
                    report["failure"] = error.localizedDescription
                }
            }
        }
        listener.onCommand = { recording in
            commandCount += 1
            let metadata = validate(recording)
            wavMetadata.append(metadata)
            if phase == "wake_only" {
                failed = true; report["reason"] = "wake_only_produced_command_audio"
            } else if metadata["valid"] as? Bool == true {
                phase = "complete"
                instruction.stringValue = t("Both local checks passed.", "Обе локальные проверки пройдены.")
            } else { failed = true; report["reason"] = "invalid_command_wav" }
        }
        listener.onFailure = { message in
            failed = true; report["reason"] = "local_audio_or_recognition_failed"
            report["failure"] = message
        }
        panel.center(); panel.orderFrontRegardless()
        let started = ProcessInfo.processInfo.systemUptime
        do {
            try await listener.start(locale: Locale(identifier: Locale.preferredLanguages.first ?? "en-US"))
            report["backend"] = listener.backend?.rawValue ?? "none"
            instructionForPhase()
            while ProcessInfo.processInfo.systemUptime - started < 45, !cancelled, !failed, phase != "complete" {
                if DesktopPermissions.screenLocked { cancelled = true; report["reason"] = "screen_locked"; break }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch is CancellationError { cancelled = true }
        catch {
            failed = true; report["reason"] = "local_start_failed"
            report["failure"] = error.localizedDescription
        }
        report["listener"] = listener.diagnosticValues
        restart?.cancel(); listener.stop()
        let passed = !cancelled && !failed && phase == "complete" && quietCount >= 1 && commandCount == 1
        report["passed"] = passed; report["phase"] = phase
        report["wakeCount"] = wakeCount; report["quietCount"] = quietCount; report["commandCount"] = commandCount
        report["recordings"] = wavMetadata
        report["elapsedSeconds"] = ProcessInfo.processInfo.systemUptime - started
        report["semanticTranscriptionChecked"] = false
        report["recognitionVerified"] = wakeCount > 0
        if report["reason"] == nil { report["reason"] = passed ? "passed" : (cancelled ? "cancelled" : "user_check_timeout") }
        return finish(report)
    }

    /// Only container metadata is inspected; PCM is never decoded or saved.
    static func validate(_ recording: VoiceRecording) -> [String: Any] {
        let data = recording.data
        guard data.count >= 44 else { return ["valid": false, "bytes": data.count] }
        let header = Array(data.prefix(44))
        func u16(_ index: Int) -> Int { Int(header[index]) | Int(header[index + 1]) << 8 }
        func u32(_ index: Int) -> Int { u16(index) | u16(index + 2) << 16 }
        let pcmBytes = data.count - 44
        let expectedDuration = Double(pcmBytes) / 48_000
        let valid = String(bytes: header[0..<4], encoding: .ascii) == "RIFF"
            && String(bytes: header[8..<16], encoding: .ascii) == "WAVEfmt "
            && String(bytes: header[36..<40], encoding: .ascii) == "data"
            && u16(20) == 1 && u16(22) == 1 && u32(24) == 24_000 && u16(34) == 16
            && u32(40) == pcmBytes && pcmBytes > 0 && pcmBytes.isMultiple(of: 2)
            && data.count <= WakeWordPolicy.maximumUploadBytes && recording.duration.isFinite
            && recording.duration > 0.2 && abs(recording.duration - expectedDuration) < 0.02
        return ["valid": valid, "bytes": data.count, "durationSeconds": recording.duration.isFinite ? recording.duration : 0,
                "sampleRate": u32(24), "channels": u16(22), "bitsPerSample": u16(34)]
    }

    private static func finish(_ report: [String: Any]) -> Int32 {
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print("WAKE_CHECK " + text)
            // Private metadata only; never an audio, transcript or API log.
            if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let directory = support.appendingPathComponent("Doppiko/Diagnostics", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let url = directory.appendingPathComponent("wake-check.json")
                    try data.write(to: url, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                } catch { /* The stdout report remains usable if disk space is low. */ }
            }
        }
        return report["passed"] as? Bool == true ? 0 : 1
    }
}

@MainActor
private final class WakeSmokeWindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    init(onClose: @escaping () -> Void) { self.onClose = onClose }
    func windowWillClose(_ notification: Notification) { onClose() }
}
