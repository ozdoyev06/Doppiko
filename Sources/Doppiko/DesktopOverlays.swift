import AppKit
import CoreGraphics
import QuartzCore

/// Every feedback surface is nonactivating and click-through. It never steals
/// keyboard focus from the application that receives the real input events.
@MainActor
private class DesktopFeedbackPanel: NSPanel {
    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isReleasedWhenClosed = false
        animationBehavior = .none
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Doppiko's folded pointer keeps its leading tip on the real HID position.
/// The small pose changes describe actual movement, mouse-down and dragging;
/// they never delay input or introduce a second simulated hit point.
@MainActor
final class DesktopAIPointer {
    private var panel: DesktopFeedbackPanel?
    private var departingPanel: DesktopFeedbackPanel?
    private var pointerView: AIPointerView?
    private var hiddenDisplay: CGDirectDisplayID?
    private var followTimer: Timer?
    private var active = false
    private var reducedMotion = false
    private var phase: DesktopCursorPhase = .idle
    private var lastPoint = CGPoint(x: CGFloat.infinity, y: CGFloat.infinity)
    private var drivenUntil: TimeInterval = 0
    var isVisible: Bool { active && panel?.isVisible == true }
    var hardwareCursorRestored: Bool { hiddenDisplay == nil }

    deinit {
        followTimer?.invalidate()
        if let hiddenDisplay { CGDisplayShowCursor(hiddenDisplay) }
    }

    func begin(at point: CGPoint, reducedMotion: Bool = false) {
        end()
        active = true
        self.reducedMotion = reducedMotion
        phase = .idle
        let id = CGMainDisplayID()
        // Reuse a hide awaiting restoration rather than increasing its count.
        let hidden = hiddenDisplay != nil || CGDisplayHideCursor(id) == .success
        if hidden, hiddenDisplay == nil { hiddenDisplay = id }
        let view = AIPointerView(frame: CGRect(x: 0, y: 0, width: 112, height: 58))
        view.drawsPointer = hidden
        view.present(reducedMotion: reducedMotion)
        let window = DesktopFeedbackPanel(frame: view.bounds)
        window.contentView = view
        panel = window
        pointerView = view
        lastPoint = CGPoint(x: CGFloat.infinity, y: CGFloat.infinity)
        move(to: point)
        window.orderFrontRegardless()
        followTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.pointerView?.advance(now: now)
                // Posted HID positions arrive asynchronously. Scripted frames
                // own the position until the system has caught up.
                if now >= self.drivenUntil {
                    self.move(to: CGEvent(source: nil)?.location ?? self.lastPoint)
                }
            }
        }
        if let followTimer { RunLoop.main.add(followTimer, forMode: .common) }
    }

    func move(to point: CGPoint) {
        guard active, point.x.isFinite, point.y.isFinite,
              abs(point.x - lastPoint.x) > 0.1 || abs(point.y - lastPoint.y) > 0.1 else { return }
        if lastPoint.x.isFinite && lastPoint.y.isFinite {
            pointerView?.noteMotion(delta: CGPoint(x: point.x - lastPoint.x, y: point.y - lastPoint.y))
        }
        lastPoint = point
        let height = CGDisplayBounds(CGMainDisplayID()).height
        panel?.setFrameOrigin(CGPoint(x: point.x - AIPointerView.tip.x,
                                     y: height - point.y - (58 - AIPointerView.tip.y)))
    }

    func drive(to point: CGPoint) {
        drivenUntil = ProcessInfo.processInfo.systemUptime + 0.04
        if phase == .idle || phase == .moving { setPhase(.moving) }
        move(to: point)
    }

    func setPhase(_ next: DesktopCursorPhase) {
        guard active else { return }
        phase = next
        pointerView?.setPhase(next)
    }

    func suspend() {
        panel?.orderOut(nil)
        departingPanel?.orderOut(nil)
        CATransaction.flush()
    }
    func resume() { if active { panel?.orderFrontRegardless() } }

    /// Normal departure leaves only the owner's wordmark for a short fade.
    /// The custom nib disappears before the hardware cursor is restored, so
    /// there are never two visible cursors or delayed emergency restoration.
    func end(immediate: Bool = true) {
        active = false
        phase = .idle
        drivenUntil = 0
        followTimer?.invalidate()
        followTimer = nil
        departingPanel?.orderOut(nil)
        departingPanel = nil
        let window = panel
        panel = nil
        if immediate || reducedMotion {
            window?.orderOut(nil)
        } else {
            pointerView?.prepareDeparture()
            pointerView?.displayIfNeeded()
        }
        pointerView = nil
        CATransaction.flush()
        if let hiddenDisplay {
            if CGDisplayShowCursor(hiddenDisplay) == .success { self.hiddenDisplay = nil }
        }
        guard !immediate, !reducedMotion, let window else { return }
        departingPanel = window
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.10
            window.animator().alphaValue = 0
        } completionHandler: { [weak self, weak window] in
            Task { @MainActor in
                guard let self, let window, self.departingPanel === window else { return }
                window.orderOut(nil)
                self.departingPanel = nil
            }
        }
    }
}

@MainActor
private final class AIPointerView: NSView {
    static let tip = CGPoint(x: 8, y: 8)
    var drawsPointer = true
    private var reducedMotion = false
    private var phase: DesktopCursorPhase = .idle
    private var scale: CGFloat = 1
    private var lean: CGFloat = 0
    private var targetLean: CGFloat = 0
    private var visibility: CGFloat = 1
    private var lastMovement: TimeInterval = 0
    private var releaseUntil: TimeInterval = 0
    override var isFlipped: Bool { true }

    func present(reducedMotion: Bool) {
        self.reducedMotion = reducedMotion
        visibility = reducedMotion ? 1 : 0
        scale = reducedMotion ? 1 : 0.94
        lean = 0
        needsDisplay = true
    }
    func setPhase(_ next: DesktopCursorPhase) {
        if phase == .pressed && next == .idle && !reducedMotion {
            releaseUntil = ProcessInfo.processInfo.systemUptime + 0.065
        }
        phase = next
        if reducedMotion { scale = 1; lean = 0 }
        needsDisplay = true
    }
    func noteMotion(delta: CGPoint) {
        targetLean = reducedMotion ? 0 : DesktopMotion.cursorLean(delta: delta)
        lastMovement = ProcessInfo.processInfo.systemUptime
    }
    func advance(now: TimeInterval) {
        guard !reducedMotion else { return }
        let targetScale: CGFloat
        switch phase {
        case .pressed: targetScale = 0.86
        case .dragging: targetScale = 0.94
        case .idle, .moving: targetScale = now < releaseUntil ? 1.035 : 1
        }
        let desiredLean: CGFloat = now - lastMovement < 0.08 ? targetLean : 0
        let priorScale = scale, priorLean = lean, priorVisibility = visibility
        scale += (targetScale - scale) * 0.45
        lean += (desiredLean - lean) * 0.30
        visibility += (1 - visibility) * 0.34
        if abs(scale - priorScale) > 0.0005 || abs(lean - priorLean) > 0.0005 || abs(visibility - priorVisibility) > 0.0005 {
            needsDisplay = true
        }
    }
    func prepareDeparture() { drawsPointer = false; needsDisplay = true }

    func showPreview(phase: DesktopCursorPhase) {
        self.phase = phase
        reducedMotion = false
        visibility = 1
        scale = phase == .pressed ? 0.86 : phase == .dragging ? 0.94 : 1
        lean = phase == .moving ? 0.10 : 0
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if drawsPointer, let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            context.concatenate(DesktopMotion.cursorTransform(anchor: Self.tip, scale: scale, lean: lean))
            context.setAlpha(visibility)
            // Two folded planes make a recognizable Doppiko nib, rather than
            // recolouring the macOS arrow. Its leading point remains (0, 0).
            let face = NSBezierPath()
            face.move(to: .zero)
            face.line(to: CGPoint(x: 3, y: 28))
            face.line(to: CGPoint(x: 11, y: 19))
            face.line(to: CGPoint(x: 28, y: 15))
            face.close()
            NSColor(white: phase == .pressed ? 0.82 : 0.98, alpha: 1).setFill()
            face.fill()
            NSColor(white: 0.06, alpha: 0.9).setStroke()
            face.lineWidth = 0.9
            face.lineJoinStyle = .round
            face.stroke()
            let fold = NSBezierPath()
            fold.move(to: CGPoint(x: 11, y: 19))
            fold.line(to: CGPoint(x: 15, y: 33))
            fold.line(to: CGPoint(x: 21, y: 30))
            fold.line(to: CGPoint(x: 17, y: 18))
            fold.close()
            NSColor(white: phase == .dragging ? 0.98 : 0.72, alpha: 1).setFill()
            fold.fill()
            fold.lineWidth = 0.8
            fold.stroke()
            if phase == .dragging {
                let grip = NSBezierPath()
                grip.move(to: CGPoint(x: 26, y: 27)); grip.line(to: CGPoint(x: 31, y: 27))
                grip.move(to: CGPoint(x: 26, y: 30)); grip.line(to: CGPoint(x: 31, y: 30))
                NSColor(white: 0.97, alpha: 0.95).setStroke()
                grip.lineWidth = 1.2
                grip.lineCapStyle = .round
                grip.stroke()
            }
            context.restoreGState()
        }
        // The wordmark has no enclosing badge, glow, ring or pulse.
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.7)
        shadow.shadowBlurRadius = 1
        shadow.shadowOffset = .zero
        ("doppiko" as NSString).draw(at: CGPoint(x: 43, y: 28), withAttributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor(white: 0.97, alpha: visibility * 0.9), .shadow: shadow
        ])
    }
}

/// Render only Doppiko-owned vector views for a diagnostic contact sheet.
/// This never reads the desktop, posts input or changes cursor visibility.
@MainActor
func writeAIPointerPreview(to url: URL) throws {
    let sheet = AIPointerPreviewSheet(frame: CGRect(x: 0, y: 0, width: 688, height: 238))
    let window = NSWindow(contentRect: sheet.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = sheet
    defer { window.orderOut(nil); window.close() }
    let phases: [DesktopCursorPhase] = [.idle, .moving, .pressed, .dragging]
    for row in 0..<2 {
        for (column, phase) in phases.enumerated() {
            let view = AIPointerView(frame: CGRect(x: CGFloat(column * 172 + 23), y: CGFloat(row * 119 + 43), width: 112, height: 58))
            view.showPreview(phase: phase)
            sheet.addSubview(view)
        }
    }
    sheet.layoutSubtreeIfNeeded()
    guard let rep = sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds) else { throw CocoaError(.fileWriteUnknown) }
    sheet.cacheDisplay(in: sheet.bounds, to: rep)
    guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

@MainActor
private final class AIPointerPreviewSheet: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let names = ["Rest", "Move", "Press", "Drag"]
        for row in 0..<2 {
            (row == 0 ? NSColor(white: 0.08, alpha: 1) : NSColor(white: 0.94, alpha: 1)).setFill()
            NSBezierPath(rect: CGRect(x: 0, y: CGFloat(row * 119), width: 688, height: 119)).fill()
            for (column, name) in names.enumerated() {
                (name as NSString).draw(at: CGPoint(x: CGFloat(column * 172 + 24), y: CGFloat(row * 119 + 17)), withAttributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: row == 0 ? NSColor(white: 0.72, alpha: 1) : NSColor(white: 0.25, alpha: 1)
                ])
            }
        }
    }
}

/// Immediate local ink while the user holds the microphone shortcut. Its
/// coordinates are also retained separately for the next clean screen request.
@MainActor
final class DesktopGestureFeedback {
    private var panel: DesktopFeedbackPanel?
    private var view: GestureInkView?
    private var active = false
    var isVisible: Bool { panel?.isVisible == true }

    func begin() {
        end()
        let screens = NSScreen.screens.map(\.frame)
        guard let first = screens.first else { return }
        let frame = screens.dropFirst().reduce(first) { $0.union($1) }
        let ink = GestureInkView(frame: CGRect(origin: .zero, size: frame.size))
        ink.screenFrame = frame
        let window = DesktopFeedbackPanel(frame: frame)
        window.contentView = ink
        panel = window
        view = ink
        active = true
        window.orderFrontRegardless()
    }
    func update(points: [CGPoint]) {
        guard active else { return }
        let next = Array(points.suffix(768))
        if view?.points.count == next.count && view?.points.last == next.last { return }
        view?.points = next
        view?.needsDisplay = true
    }
    func suspend() { panel?.orderOut(nil); CATransaction.flush() }
    func resume() { if active { panel?.orderFrontRegardless() } }
    func end() {
        active = false
        panel?.orderOut(nil)
        CATransaction.flush()
        panel = nil
        view = nil
    }
}

@MainActor
private final class GestureInkView: NSView {
    var screenFrame = CGRect.zero
    var points: [CGPoint] = []
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard points.count > 1 else { return }
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let local = points.map { CGPoint(x: $0.x - screenFrame.minX,
                                         y: $0.y - mainHeight + screenFrame.maxY) }
        let path = NSBezierPath()
        path.move(to: local[0])
        // Midpoint quadratic interpolation removes the sampled polygon feel
        // without moving the recorded model coordinates away from the hand.
        for index in 1..<local.count {
            let a = local[index - 1], b = local[index]
            let midpoint = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            path.curve(to: midpoint, controlPoint1: a, controlPoint2: a)
        }
        if let last = local.last { path.line(to: last) }
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(0.42).setStroke()
        path.lineWidth = 2.6
        path.stroke()
        NSColor(white: 0.97, alpha: 0.9).setStroke()
        path.lineWidth = 1.4
        path.stroke()
    }
}

struct ScreenDrawing { let shape: String; let points: [CGPoint]; let text: String }

/// A single progress clock controls both the real painted path and its nib.
@MainActor
final class DrawingStrokeProgress {
    private let strokes: [CAShapeLayer]
    private let label: CATextLayer?
    init(strokes: [CAShapeLayer], label: CATextLayer?) { self.strokes = strokes; self.label = label }
    func set(_ value: Double) {
        let progress = min(1, max(0, value.isFinite ? value : 0))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for stroke in strokes { stroke.strokeEnd = CGFloat(progress) }
        label?.opacity = Float(min(1, progress * 5))
        CATransaction.commit()
        CATransaction.flush()
    }
}

@MainActor
final class DrawingPanel: NSPanel {
    let drawingView: DrawingView
    init(frame: CGRect) {
        drawingView = DrawingView(frame: CGRect(origin: .zero, size: frame.size))
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isReleasedWhenClosed = false
        contentView = drawingView
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Drawing layers animate the real vector stroke rather than flashing a full
/// outline. There is no repeating timer or glow after the stroke completes.
@MainActor
final class DrawingView: NSView {
    private var groups: [CALayer] = []
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    required init?(coder: NSCoder) { return nil }

    @discardableResult
    func add(_ drawing: ScreenDrawing, animated: Bool, manualProgress: Bool = false) -> DrawingStrokeProgress? {
        let trace = DesktopDrawingGeometry.trace(shape: drawing.shape, points: drawing.points)
        guard let first = drawing.points.first, let start = trace.first, trace.count > 1, let layer else { return nil }
        let group = CALayer()
        group.frame = bounds
        layer.addSublayer(group)
        groups.append(group)
        if groups.count > 32 { groups.removeFirst().removeFromSuperlayer() }
        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: bounds.height - p.y) }
        let path = CGMutablePath()
        path.move(to: local(start))
        for point in trace.dropFirst() { path.addLine(to: local(point)) }
        var strokes: [CAShapeLayer] = []
        var textLayer: CATextLayer?
        for (width, color) in [(CGFloat(3), NSColor.black.withAlphaComponent(0.45)),
                               (CGFloat(1.7), NSColor(white: 0.97, alpha: 0.96))] {
            let stroke = CAShapeLayer()
            stroke.frame = bounds
            stroke.path = path
            stroke.fillColor = nil
            stroke.strokeColor = color.cgColor
            stroke.lineWidth = width
            stroke.lineCap = .round
            stroke.lineJoin = .round
            stroke.strokeEnd = manualProgress ? 0 : 1
            group.addSublayer(stroke)
            strokes.append(stroke)
            if animated && !manualProgress {
                let animation = CABasicAnimation(keyPath: "strokeEnd")
                animation.fromValue = 0
                animation.toValue = 1
                animation.duration = 0.24
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                stroke.add(animation, forKey: "write")
            }
        }
        if !drawing.text.isEmpty {
            let font = NSFont.systemFont(ofSize: 12, weight: .medium)
            let attributed = NSAttributedString(string: drawing.text, attributes: [.font: font, .foregroundColor: NSColor(white: 0.97, alpha: 1)])
            let label = CATextLayer()
            label.string = attributed
            label.contentsScale = window?.backingScaleFactor ?? 2
            label.truncationMode = .end
            label.alignmentMode = .center
            label.backgroundColor = NSColor(white: 0.07, alpha: 0.82).cgColor
            label.cornerRadius = 4
            let width = min(280, max(24, attributed.size().width + 14))
            label.frame = CGRect(x: min(max(8, first.x), max(8, bounds.width - width - 8)),
                                 y: min(max(8, bounds.height - first.y + 6), max(8, bounds.height - 24)), width: width, height: 21)
            label.opacity = manualProgress ? 0 : 1
            group.addSublayer(label)
            textLayer = label
        }
        return DrawingStrokeProgress(strokes: strokes, label: textLayer)
    }
}
