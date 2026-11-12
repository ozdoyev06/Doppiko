import ApplicationServices
import AppKit
import CoreGraphics
import Foundation

/// Explicit accessibility-permission gate and bounded Core Graphics cursor events.
final class SystemCursor {
    var hasAccessibility: Bool { AXIsProcessTrusted() }

    func requestAccessibilityPrompt() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func move(_ vector: CursorVector, elapsed: Double) -> CGPoint? {
        guard hasAccessibility, vector.x.isFinite, vector.y.isFinite,
              elapsed > 0, elapsed < 0.5 else { return nil }
        guard let current = CGEvent(source: nil)?.location,
              current.x.isFinite, current.y.isFinite else { return nil }
        // Cap movement to keep a tracking glitch from causing a large jump.
        let dt = min(max(elapsed, 1.0 / 120.0), 0.10)
        let dx = max(-65, min(65, vector.x * dt))
        let dy = max(-65, min(65, vector.y * dt))
        let proposed = CGPoint(x: current.x + dx, y: current.y + dy)
        let target = clampToDisplay(proposed, current: current)
        guard abs(target.x - current.x) > 0.1 || abs(target.y - current.y) > 0.1 else { return current }
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                  mouseCursorPosition: target, mouseButton: .left) else { return nil }
        event.post(tap: .cghidEventTap)
        return target
    }

    func leftClick(at position: CGPoint) {
        guard hasAccessibility, position.x.isFinite, position.y.isFinite else { return }
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                 mouseCursorPosition: position, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                               mouseCursorPosition: position, mouseButton: .left) else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func clampToDisplay(_ proposed: CGPoint, current: CGPoint) -> CGPoint {
        var count: UInt32 = 0
        _ = CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return current }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        _ = CGGetActiveDisplayList(count, &ids, &count)
        let frames = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        return HeadScreenGeometry.clamp(proposed, current: current, displays: frames)
    }
}

struct DwellClickController {
    private var anchor: CGPoint?
    private var firstStable: TimeInterval?
    private var mustLeave: CGPoint?

    mutating func reset() {
        anchor = nil
        firstStable = nil
        mustLeave = nil
    }

    mutating func shouldClick(at position: CGPoint, time: TimeInterval) -> Bool {
        guard position.x.isFinite, position.y.isFinite, time.isFinite else {
            reset()
            return false
        }
        if let firstStable, time < firstStable { reset() }
        func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
        if let mustLeave {
            if distance(position, mustLeave) < 48 { return false }
            self.mustLeave = nil
        }
        guard let anchor, let firstStable else {
            anchor = position
            firstStable = time
            return false
        }
        if distance(position, anchor) > 20 {
            self.anchor = position
            self.firstStable = time
            return false
        }
        if time - firstStable >= 1.7 {
            mustLeave = position
            self.anchor = nil
            self.firstStable = nil
            return true
        }
        return false
    }
}
