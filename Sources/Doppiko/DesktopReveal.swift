import AppKit
import CoreGraphics
import Foundation

struct DesktopRevealResult {
    let hiddenApplicationCount: Int
    let remainingVisibleApplicationNames: [String]
    var desktopMayBeOccluded: Bool { !remainingVisibleApplicationNames.isEmpty }
}

/// A temporary visibility lease, never a window close/minimize or a change to
/// the user's wallpaper/preferences. Only apps this lease hid are restored.
@MainActor
final class DesktopRevealLease {
    private var hidden: [NSRunningApplication] = []
    private(set) var isActive = false

    deinit {
        let applications = hidden
        if Thread.isMainThread {
            MainActor.assumeIsolated { DesktopRevealLease.restore(applications) }
        } else {
            DispatchQueue.main.async { DesktopRevealLease.restore(applications) }
        }
    }

    func reveal() {
        guard !isActive else { return }
        isActive = true
        for application in Self.visibleRegularApplications() {
            if application.hide() { hidden.append(application) }
        }
    }

    func result() -> DesktopRevealResult {
        DesktopRevealResult(hiddenApplicationCount: hidden.filter { !$0.isTerminated && $0.isHidden }.count,
                            remainingVisibleApplicationNames: Self.visibleRegularApplications().map {
            $0.localizedName ?? $0.bundleIdentifier ?? "Приложение"
        })
    }

    func restore() {
        let applications = hidden
        hidden = []
        isActive = false
        DesktopRevealLease.restore(applications)
    }

    private static func restore(_ applications: [NSRunningApplication]) {
        for application in applications where !application.isTerminated && application.isHidden {
            // unhide() does not explicitly activate or launch an application.
            _ = application.unhide()
        }
    }

    private static func visibleRegularApplications() -> [NSRunningApplication] {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String:Any]] else { return [] }
        var visible = Set<pid_t>()
        for window in windows {
            guard (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let bounds = window[kCGWindowBounds as String] as? [String:Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.width > 1, rect.height > 1,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            visible.insert(pid)
        }
        return NSWorkspace.shared.runningApplications.filter {
            visible.contains($0.processIdentifier) && $0.activationPolicy == .regular
                && !$0.isHidden && !$0.isTerminated
                && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                && $0.bundleIdentifier != "app.doppiko.desktop"
        }
    }
}
