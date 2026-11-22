import AppKit
import ApplicationServices
import CoreGraphics

struct GuideWindow: Equatable, Sendable {
    let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let layer: Int

    @MainActor static func excludedPanels() -> Set<CGWindowID> {
        let excluded = ["DoppikoFeedback", "DoppikoGuideCard", "DoppikoCompanion", "DoppikoRegionPicker"]
        return Set(NSApp.windows.compactMap {
            guard $0.windowNumber > 0, excluded.contains($0.identifier?.rawValue ?? "") else { return nil }
            return CGWindowID($0.windowNumber)
        })
    }

    static func list(excluding excluded: Set<CGWindowID>) throws -> [GuideWindow] {
        guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            throw DesktopError.captureFailed
        }
        return rows.compactMap { row in
            guard let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value, id > 0, !excluded.contains(id),
                  let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: raw) else { return nil }
            return .init(id: id, pid: pid, bounds: rect, layer: layer)
        }
    }

    static func image(in rect: CGRect, windows: [Self], bestResolution: Bool = false) -> CGImage? {
        guard let ids = CFArrayCreateMutable(nil, 0, nil) else { return nil }
        for window in windows where window.bounds.intersects(rect) {
            CFArrayAppendValue(ids, UnsafeRawPointer(bitPattern: UInt(window.id)))
        }
        guard CFArrayGetCount(ids) > 0 else { return nil }
        return CGImage(windowListFromArrayScreenBounds: rect, windowArray: ids,
                       imageOption: bestResolution ? .bestResolution : .nominalResolution)
    }
}

enum GuideVisibility: Equatable {
    case visible
    case covered(GuideWindow, at: CGPoint)
    case changed
}

/// Compare a small, color-managed thumbnail of the actual subject. A moving clock, another
/// app gaining focus off-target, or scrolling the Doppiko card doesn't invalidate the plan.
struct GuidePatch: Sendable {
    let rgb: [UInt8]
    init(_ image: CGImage) throws {
        let width = 20, height = 16
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { throw DesktopError.captureFailed }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        rgb = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }
    func differs(from other: Self) -> Bool {
        var changed = 0, total = 0
        for index in stride(from: 0, to: rgb.count, by: 4) {
            let distance = (0..<3).reduce(0) { $0 + abs(Int(rgb[index + $1]) - Int(other.rgb[index + $1])) } / 3
            if distance > 25 { changed += 1 }
            total += distance
        }
        let pixels = rgb.count / 4
        return changed * 100 > pixels * 17 || total > pixels * 20
    }
}

struct GuideScene: Sendable {
    let windows: [GuideWindow]
    let sampleArea: CGRect
    let reference: GuidePatch
    let probes: [CGPoint]
    let displayID: CGDirectDisplayID
    let displayBounds: CGRect

    init(stop: GuideStop, image: CGImage, snapshot: DesktopSnapshot) throws {
        guard let windows = snapshot.guideWindows else { throw DesktopError.captureFailed }
        self.windows = windows
        displayID = snapshot.displayID
        displayBounds = snapshot.displayBounds
        let region = stop.imageRects[0]
        guard let crop = image.cropping(to: region) else { throw DesktopError.captureFailed }
        reference = try GuidePatch(crop)
        sampleArea = snapshot.quartzRect(for: region)
        let rect = sampleArea
        probes = [stop.point, CGPoint(x: rect.midX, y: rect.midY)] + [0.25, 0.75].flatMap { x in
            [0.25, 0.75].map { y in CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y) }
        }
    }

    func classify(windows current: [GuideWindow], patch: GuidePatch) -> GuideVisibility {
        guard reference.differs(from: patch) else { return .visible }
        let regular = current.filter { $0.layer == 0 }
        for point in probes {
            let original = windows.first { $0.layer == 0 && $0.bounds.contains(point) }
            guard let now = regular.first(where: { $0.bounds.contains(point) }), now != original else { continue }
            if let original {
                // A moved original is stale geometry, even if a different window now occupies its old place.
                guard now.id != original.id, regular.contains(original) else { continue }
            }
            return .covered(now, at: point)
        }
        return .changed
    }

    func inspect(excluding ids: Set<CGWindowID>) async throws -> GuideVisibility {
        try await Task.detached(priority: .userInitiated) {
            guard CGDisplayIsActive(displayID) != 0, CGDisplayBounds(displayID) == displayBounds,
                  CGDisplayIsAsleep(displayID) == 0 else { return .changed }
            guard CGPreflightScreenCaptureAccess() else { throw DesktopError.screenPermission }
            let current = try GuideWindow.list(excluding: ids)
            guard let pixels = GuideWindow.image(in: sampleArea, windows: current) else { throw DesktopError.captureFailed }
            return try classify(windows: current, patch: GuidePatch(pixels))
        }.value
    }
}

/// Keep the entire title bar on its original display, clear all remaining subjects, and
/// choose the shortest displacement. If the window cannot fit, minimization is the fallback.
enum GuideWindowPlacement {
    static func frame(for window: CGRect, avoiding subjects: [CGRect], within display: CGRect) -> CGRect? {
        guard display.width >= window.width, display.height >= window.height, !subjects.isEmpty else { return nil }
        let blocked = subjects.map { $0.insetBy(dx: -12, dy: -12) }
        let xs = [window.minX, display.minX, display.maxX - window.width] + blocked.flatMap { [$0.minX - window.width, $0.maxX] }
        let ys = [window.minY, display.minY, display.maxY - window.height] + blocked.flatMap { [$0.minY - window.height, $0.maxY] }
        var best: CGRect?, distance = CGFloat.infinity
        for x in xs {
            for y in ys {
                let rect = CGRect(x: x.rounded(.awayFromZero), y: y.rounded(.awayFromZero), width: window.width, height: window.height)
                guard display.contains(rect), blocked.allSatisfy({ rect.intersection($0).isEmpty }) else { continue }
                let travel = hypot(rect.minX - window.minX, rect.minY - window.minY)
                if travel < distance { best = rect; distance = travel }
            }
        }
        return best
    }
}

/// Move or minimize only a uniquely matched, ordinary window actually covering this subject.
/// Retain its AX reference for restoration. Dialogs, sheets, full-screen windows and protected apps are left alone.
@MainActor
final class GuideWindowRecovery {
    private enum Change {
        case moved(AXUIElement, original: CGRect, placed: CGRect)
        case minimized(AXUIElement)
    }
    private var changes: [Change] = []
    private var attempted = Set<CGWindowID>()

    func uncover(_ cover: GuideWindow, at point: CGPoint, avoiding subjects: [CGRect]) -> Bool {
        guard DesktopPermissions.accessibilityGranted, !DesktopPermissions.screenLocked,
              !DesktopInputOrigin.stopRequested, !Task.isCancelled,
              cover.pid != ProcessInfo.processInfo.processIdentifier, cover.layer == 0,
              !attempted.contains(cover.id), changes.count < 4,
              NSEvent.pressedMouseButtons == 0,
              let app = NSRunningApplication(processIdentifier: cover.pid), app.activationPolicy == .regular,
              NativeApplicationInputPolicy.applicationPermitsInput(bundleID: app.bundleIdentifier, name: app.localizedName)
        else { return false }
        func stillCovers() -> Bool {
            guard let stack = try? GuideWindow.list(excluding: GuideWindow.excludedPanels()) else { return false }
            let ordinary = stack.filter { $0.layer == 0 }
            return ordinary.first { $0.bounds.contains(point) } == cover &&
                ordinary.filter { $0.pid == cover.pid && Self.matches($0.bounds, cover.bounds) }.count == 1
        }
        guard stillCovers() else { return false }
        let owner = AXUIElementCreateApplication(cover.pid)
        AXUIElementSetMessagingTimeout(owner, 0.25)
        guard let windows = Self.value(owner, kAXWindowsAttribute) as? [AXUIElement] else { return false }
        let matches = windows.filter { element in
            guard let rect = Self.frame(element) else { return false }
            return Self.matches(rect, cover.bounds)
        }
        guard matches.count == 1, let window = matches.first,
              Self.value(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              (Self.value(window, kAXMinimizedAttribute) as? NSNumber)?.boolValue == false,
              (Self.value(window, "AXFullScreen") as? NSNumber)?.boolValue != true,
              (Self.value(window, kAXModalAttribute) as? NSNumber)?.boolValue != true,
              (Self.value(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty,
              !(Self.value(window, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains(where: {
                  Self.value($0, kAXRoleAttribute) as? String == kAXSheetRole
              }),
              stillCovers() else { return false }
        attempted.insert(cover.id)
        let screenTop = CGDisplayBounds(CGMainDisplayID()).height
        let nativePoint = CGPoint(x: point.x, y: screenTop - point.y)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(nativePoint) }) {
            let native = screen.visibleFrame
            let visible = CGRect(x: native.minX, y: screenTop - native.maxY, width: native.width, height: native.height)
            if let placement = GuideWindowPlacement.frame(for: cover.bounds, avoiding: subjects, within: visible),
               Self.move(window, to: placement.origin) {
                if let actual = Self.frame(window), Self.matches(actual, placement) {
                    changes.append(.moved(window, original: cover.bounds, placed: actual))
                    return true
                }
                // Some apps constrain positions. Undo a partial move before trying another action.
                if let actual = Self.frame(window), !Self.matches(actual, cover.bounds) { _ = Self.move(window, to: cover.bounds.origin) }
            }
        }
        guard stillCovers(), AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
        changes.append(.minimized(window))
        return true
    }

    func restore() {
        for change in changes.reversed() {
            switch change {
            case let .moved(window, original, placed):
                if let rect = Self.frame(window), Self.matches(rect, placed),
                   (Self.value(window, kAXMinimizedAttribute) as? NSNumber)?.boolValue == false {
                    _ = Self.move(window, to: original.origin)
                }
            case let .minimized(window):
                if (Self.value(window, kAXMinimizedAttribute) as? NSNumber)?.boolValue == true {
                    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
            }
        }
        changes.removeAll()
    }

    private static func move(_ window: AXUIElement, to origin: CGPoint) -> Bool {
        var point = origin
        guard let position = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position) == .success
    }
    private static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 &&
        abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }
    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }
    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let p = value(element, kAXPositionAttribute), let s = value(element, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

struct GuideSceneChanged: Error {
    let completed: [String]
    let pending: [String]
    var replanningHint: String {
        "The visible subject changed. Only completed explanations: " + completed.joined(separator: " / ") +
        ". Still to locate on the fresh screen: " + pending.joined(separator: " / ") +
        ". Continue from the first unfinished subject. Keep the original objective and skip the introduction."
    }
}
