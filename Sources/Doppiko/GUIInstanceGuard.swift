import AppKit
import Darwin
import Foundation

/// Only the ordinary GUI owns this lock. Diagnostic processes must never
/// install a second global hotkey monitor or compete for the same recording.
@MainActor
final class GUIInstanceGuard {
    static let showMainNotification = Notification.Name("app.doppiko.desktop.show-main")
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { Darwin.close(descriptor) }

    private static var lockURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("Doppiko", isDirectory: true)
            .appendingPathComponent("gui-instance.lock")
    }

    /// nil means an existing GUI still owns the kernel lock. An abandoned
    /// file is harmless: macOS releases flock automatically when a process exits.
    static func acquire() throws -> GUIInstanceGuard? {
        let url = lockURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                               withIntermediateDirectories: true)
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else { throw posixError() }
        var retained = false
        defer { if !retained { Darwin.close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_uid == getuid() else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        guard fchmod(fd, mode_t(0o600)) == 0 else { throw posixError() }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { return nil }
            throw posixError()
        }
        guard ftruncate(fd, 0) == 0 else { throw posixError() }
        let pid = Array("\(getpid())\n".utf8)
        let written = pid.withUnsafeBytes { bytes in Darwin.write(fd, bytes.baseAddress, bytes.count) }
        guard written == pid.count else { throw posixError() }
        retained = true
        return GUIInstanceGuard(descriptor: fd)
    }

    static func activateExisting() {
        let identifier = Bundle.main.bundleIdentifier ?? "app.doppiko.desktop"
        if let value = try? String(contentsOf: lockURL, encoding: .utf8),
           let pid = pid_t(value.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid != getpid(), let app = NSRunningApplication(processIdentifier: pid),
           app.bundleIdentifier == identifier {
            app.activate(options: [.activateAllWindows])
        }
        DistributedNotificationCenter.default().postNotificationName(
            showMainNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

enum DoppikoCommandLine {
    /// This is a background GUI launch, so it still owns the ordinary GUI lock
    /// and installs the same physical-modifier observer as a normal launch.
    static let guiLaunchOptions: Set<String> = ["--hotkey-launch"]
    static let diagnosticModes: Set<String> = [
        "--calculator-preview", "--audio-smoke", "--microphone-check", "--response-check", "--file-check", "--motor-coast-check", "--game-input-check", "--independent-input-check", "--independent-input-fixture", "--multi-gesture-check", "--gesture-capture-smoke",
        "--guide-check", "--driver-smoke", "--gesture-smoke", "--desktop-smoke", "--model-smoke", "--app-agent-smoke", "--web-reader-smoke", "--web-research-smoke", "--speech-output-check", "--greeting-smoke", "--computer-use-smoke", "--cua-driver-check", "--assistant-pointer-check",
        "--api-smoke", "--snapshot", "--screen-preview", "--wallpaper-preview", "--wallpaper-smoke", "--canvas-smoke", "--speech-transport-smoke", "--vision-smoke", "--trail-smoke", "--trail-capture-smoke", "--pointing-memory-smoke", "--edit-memory-smoke", "--edit-memory-fixture"
    ]

    static let help = """
    Doppiko: launch normally with no arguments.
    Background GUI launch: --hotkey-launch (the shortcut helper).
    Diagnostic modes: --calculator-preview, --audio-smoke,
    --cua-driver-check (local embedded driver, display geometry and permission attribution; no input),
    --guide-check (local two-subject tour, cards and reversible window recovery; add voice for two paid TTS sentences),
    --microphone-check (three short local recordings, deleted immediately; no API or playback),
    --response-check (offline streamed-client, citations and search-fee fixture; no network, keychain, microphone or screen),
    --file-check (moves and restores disposable temporary fixtures only; no user files or API),
    --motor-coast-check (live OpenAI and keyboard in running Motor Coast, $0.12 cap, local game-window frames),
    --game-input-check (actual held keys only in an owned fixture; close normal Doppiko first; no games or API),
    --independent-input-check (AX and virtual-cursor checks in an isolated fixture; no API or hardware mouse input),
    --independent-input-fixture MARKER (private disposable child for the preceding check),
    --multi-gesture-check (three synthetic objects and original-pixel checks; no API or hardware input),
    --gesture-capture-smoke, --driver-smoke, --gesture-smoke,
    --desktop-smoke, --model-smoke, --api-smoke, --snapshot DIRECTORY,
    --screen-preview, --wallpaper-preview, --wallpaper-smoke, --canvas-smoke,
    --speech-transport-smoke (connection checks only; no audio generation).
    --vision-smoke (read temporary synthetic screen fixtures; no desktop actions).
    --trail-smoke (synthetic cursor-trail previews and lifecycle checks; no API or microphone).
    --trail-capture-smoke (pixel checks on covered synthetic screens; no API or microphone).
    --pointing-memory-smoke (one paid vision request to read a numbered synthetic memory tile).
    --edit-memory-smoke (edit and restore only a synthetic child fixture; no API, microphone or screen capture).
    --edit-memory-fixture MARKER (private fixture for the preceding check).
    Use exactly one diagnostic mode. API smoke checks may incur OpenAI charges.
    """

    static func validationError(arguments: [String]) -> String? {
        let options = arguments.dropFirst().filter { $0.hasPrefix("--") }
        guard options.allSatisfy({ diagnosticModes.contains($0) || guiLaunchOptions.contains($0) }) else {
            // Do not echo arbitrary arguments: a mistaken option could contain a key.
            return "Unknown Doppiko command-line option. Use --help."
        }
        if options.contains("--hotkey-launch"), options.count > 1 {
            return "The hotkey launch option cannot be combined with another launch mode."
        }
        guard options.filter({ diagnosticModes.contains($0) }).count <= 1 else {
            return "Choose exactly one Doppiko diagnostic mode."
        }
        if let index = arguments.firstIndex(of: "--snapshot") {
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-"),
                  !arguments[index + 1].isEmpty else { return "--snapshot requires a directory." }
        }
        if let index = arguments.firstIndex(of: "--edit-memory-fixture") {
            guard index + 1 < arguments.count, UUID(uuidString: arguments[index + 1]) != nil else {
                return "--edit-memory-fixture requires a synthetic UUID marker."
            }
        }
        if let index = arguments.firstIndex(of: "--independent-input-fixture") {
            guard index + 1 < arguments.count, UUID(uuidString: arguments[index + 1]) != nil else {
                return "--independent-input-fixture requires a synthetic UUID marker."
            }
        }
        return nil
    }
}
