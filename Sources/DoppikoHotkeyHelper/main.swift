import AppKit
import CoreGraphics
import Darwin
import Foundation

/// This process only watches the two hardware modifier flags. It never records
/// audio, reads ordinary keys, captures the screen, or posts an input event.
@MainActor
private final class HotkeyLauncher: NSObject {
    private let appURL: URL
    private let probe: Bool
    private var policy = HotkeyLaunchPolicy()
    private var timer: Timer?
    private var lastChordHeld = false
    private var chord = ActivationChord.readApplicationPreference()
    private var lastPreferenceRead: TimeInterval = -.infinity
    private var waitsForModifierRelease = false

    init(appURL: URL, probe: Bool) {
        self.appURL = appURL
        self.probe = probe
        super.init()
    }

    func start() {
        if probe {
            guard !sessionLocked else { finishProbe(launched: false, reason: "session-locked", status: 1); return }
            guard !mainRunning else { finishProbe(launched: false, reason: "already-running", status: 0); return }
            openApplication(attemptID: nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(chordPreferenceChanged(_:)),
            name: ActivationChord.changedNotification, object: ActivationChord.applicationDomain)
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.005
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        poll()
    }

    private func poll() {
        let flags = CGEventSource.flagsState(.hidSystemState)
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastPreferenceRead >= 1 { refreshChord(flags: flags, now: now) }
        if waitsForModifierRelease {
            guard !ActivationChord.anyModifierHeld(in: flags) else { return }
            waitsForModifierRelease = false
            lastChordHeld = false
            policy.resetAfterChordChange(chordHeld: false)
            return
        }
        let held = chord.isHeld(in: flags)
        guard held != lastChordHeld else { return }
        lastChordHeld = held
        if !held {
            _ = policy.shouldLaunch(chordHeld: false, mainRunning: false, sessionLocked: true, now: now)
            return
        }
        // Read only the two app preferences, only on a fresh physical chord.
        // An explicit off remains effective even if unloading launchd failed.
        let domain = "app.doppiko.desktop" as CFString
        CFPreferencesAppSynchronize(domain)
        let shortcutEnabled = CFPreferencesCopyAppValue("doppiko.shortcutEnabled" as CFString, domain) as? Bool ?? true
        let launcherEnabled = CFPreferencesCopyAppValue("doppiko.launchWhenClosedEnabled" as CFString, domain) as? Bool ?? true
        guard shortcutEnabled && launcherEnabled else {
            _ = policy.shouldLaunch(chordHeld: true, mainRunning: false, sessionLocked: true, now: now)
            return
        }
        // Consume releases and suppressed edges too. Holding through a GUI exit
        // or through unlock must not become a new request.
        guard policy.shouldLaunch(chordHeld: held, mainRunning: mainRunning,
                                  sessionLocked: sessionLocked, now: now) else { return }
        openApplication(attemptID: policy.activeAttemptID)
    }

    @objc private func chordPreferenceChanged(_ notification: Notification) {
        refreshChord(flags: CGEventSource.flagsState(.hidSystemState), now: ProcessInfo.processInfo.systemUptime)
    }

    private func refreshChord(flags: CGEventFlags, now: TimeInterval) {
        lastPreferenceRead = now
        let selected = ActivationChord.readApplicationPreference()
        guard selected != chord else { return }
        chord = selected
        waitsForModifierRelease = ActivationChord.anyModifierHeld(in: flags)
        lastChordHeld = selected.isHeld(in: flags)
        policy.resetAfterChordChange(chordHeld: lastChordHeld)
    }

    deinit { DistributedNotificationCenter.default().removeObserver(self) }

    private func openApplication(attemptID: UInt64?) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        // A diagnostic CLI has the same bundle identifier but does not own the
        // GUI lock. Make LaunchServices start the actual GUI in that case.
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--hotkey-launch"]
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self else { return }
                let succeeded = app != nil && error == nil
                self.policy.recordLaunchResult(succeeded: succeeded,
                                               now: ProcessInfo.processInfo.systemUptime,
                                               attemptID: attemptID)
                if self.probe {
                    self.finishProbe(launched: succeeded, reason: succeeded ? "opened" : "open-failed",
                                     status: succeeded ? 0 : 1)
                }
            }
        }
    }

    /// Opening an existing owned regular lock file neither modifies its PID nor
    /// takes over the GUI. flock is released immediately after this probe.
    private var mainRunning: Bool {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let url = support.appendingPathComponent("Doppiko/gui-instance.lock")
        let fd = Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 { return errno != ENOENT }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_uid == getuid(),
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return true }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return true }
        flock(fd, LOCK_UN)
        return false
    }

    private var sessionLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        if session["CGSSessionScreenIsLocked"] as? Bool == true { return true }
        if let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool, !onConsole { return true }
        if let uid = session[kCGSessionUserIDKey as String] as? NSNumber, uid.uint32Value != getuid() { return true }
        return false
    }

    private func finishProbe(launched: Bool, reason: String, status: Int32) {
        // Fixed values only: command-line arguments and arbitrary error text are
        // deliberately excluded from diagnostic output.
        print("{\"launched\":\(launched),\"reason\":\"\(reason)\"}")
        fflush(stdout)
        Darwin.exit(status)
    }
}

@main
private struct DoppikoHotkeyHelper {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let probe = arguments.contains("--launch-probe")
        guard let index = arguments.firstIndex(of: "--app-path"), index + 1 < arguments.count,
              arguments.enumerated().allSatisfy({ offset, value in
                  offset == index + 1 || value == "--app-path" || value == "--launch-probe"
              }) else {
            fputs("DoppikoHotkeyHelper requires --app-path APP [--launch-probe].\n", stderr)
            Darwin.exit(2)
        }
        let appURL = URL(fileURLWithPath: arguments[index + 1], isDirectory: true).standardizedFileURL
        guard appURL.pathExtension == "app",
              Bundle(url: appURL)?.bundleIdentifier == "app.doppiko.desktop",
              FileManager.default.isExecutableFile(atPath: appURL.appendingPathComponent("Contents/MacOS/Doppiko").path) else {
            fputs("The Doppiko app bundle is unavailable.\n", stderr)
            Darwin.exit(2)
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        let launcher = HotkeyLauncher(appURL: appURL, probe: probe)
        launcher.start()
        withExtendedLifetime(launcher) { application.run() }
    }
}
