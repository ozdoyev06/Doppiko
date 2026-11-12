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

/// Short, compositor-faded strokes. Geometry is deliberately independent of
/// the dense gesture record sent to the model: visual ink can disappear while
/// a completed circle remains available as pointing context.
@MainActor
final class DesktopGestureFeedback {
    private var panel: DesktopFeedbackPanel?
    private var renderer: GestureTrailRenderer?
    private var trail = GestureTrail()
    private var cleanupTimer: Timer?
    private var screenFrame = CGRect.zero
    private var active = false
    private var reducedMotion = false
    private var suspensionDepth = 0
    var isVisible: Bool { panel?.isVisible == true }

    deinit { cleanupTimer?.invalidate() }

    func begin(reducedMotion: Bool = false) {
        end()
        let screens = NSScreen.screens.map(\.frame)
        guard let first = screens.first else { return }
        screenFrame = screens.dropFirst().reduce(first) { $0.union($1) }
        self.reducedMotion = reducedMotion
        let host = GestureTrailHostView(frame: CGRect(origin: .zero, size: screenFrame.size))
        let nextRenderer = GestureTrailRenderer()
        nextRenderer.layer.frame = host.bounds
        host.layer?.addSublayer(nextRenderer.layer)
        let window = DesktopFeedbackPanel(frame: screenFrame)
        window.contentView = host
        panel = window
        renderer = nextRenderer
        active = true
        window.orderFrontRegardless()
        let timer = Timer(timeInterval: 0.10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(at: ProcessInfo.processInfo.systemUptime) }
        }
        cleanupTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func update(point: CGPoint, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard active else { return }
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let local = CGPoint(x: point.x - screenFrame.minX,
                            y: mainHeight - point.y - screenFrame.minY)
        if trail.append(point: local, at: time) { refresh(at: time) }
    }

    /// Normal key release lets each stroke finish its own remaining fade.
    func finish() {
        active = false
        refresh(at: ProcessInfo.processInfo.systemUptime)
    }

    /// Balanced capture suspension includes a tail which is already fading.
    func suspend() {
        suspensionDepth += 1
        panel?.orderOut(nil)
        CATransaction.flush()
    }
    func resume() {
        suspensionDepth = max(0, suspensionDepth - 1)
        guard suspensionDepth == 0 else { return }
        refresh(at: ProcessInfo.processInfo.systemUptime)
        if active || !trail.chunks(at: ProcessInfo.processInfo.systemUptime).isEmpty {
            panel?.orderFrontRegardless()
        }
    }

    /// Esc, cancellation, a new hold and application exit clear immediately.
    func end() {
        active = false
        cleanupTimer?.invalidate(); cleanupTimer = nil
        panel?.orderOut(nil)
        renderer?.clear()
        CATransaction.flush()
        panel = nil; renderer = nil
        trail.clear()
        suspensionDepth = 0
    }

    private func refresh(at now: TimeInterval) {
        trail.prune(at: now)
        let chunks = trail.chunks(at: now)
        guard active || !chunks.isEmpty else { end(); return }
        renderer?.update(chunks: chunks, at: now, reducedMotion: reducedMotion)
    }
}

@MainActor
private final class GestureTrailHostView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
    required init?(coder: NSCoder) { nil }
}

/// Pooled, small Core Animation surfaces give the trail a 60 Hz fade without
/// redrawing a display-sized bitmap or reblurring the whole path every frame.
/// Static previews use this exact renderer, with age-driven model opacity.
@MainActor
final class GestureTrailRenderer {
    let layer = CALayer()
    private final class Stroke {
        let container = CALayer()
        let contrast = CAShapeLayer()
        let core = CAShapeLayer()
        var curves: [GestureTrailCurve] = []
        var animated = false
        init() {
            container.addSublayer(contrast)
            container.addSublayer(core)
            for shape in [contrast, core] {
                shape.fillColor = nil
                shape.lineCap = .round
                shape.lineJoin = .round
                shape.allowsEdgeAntialiasing = true
            }
        }
    }
    private var strokes: [Int64: Stroke] = [:]
    private var recycled: [Stroke] = []
    var layerCount: Int { strokes.count }

    func update(chunks: [GestureTrailChunk], at now: TimeInterval,
                animated: Bool = true, reducedMotion: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let visible = chunks.filter { !$0.curves.isEmpty && GestureTrail.opacity(age: now - $0.born) > 0 }
        let ids = Set(visible.map(\.id))
        for id in Array(strokes.keys) where !ids.contains(id) {
            if let stroke = strokes.removeValue(forKey: id) {
                stroke.container.removeFromSuperlayer()
                stroke.container.removeAllAnimations()
                stroke.curves = []
                stroke.animated = false
                if recycled.count < 8 { recycled.append(stroke) }
            }
        }
        for chunk in visible {
            let fresh = strokes[chunk.id] == nil
            let stroke = strokes[chunk.id] ?? recycled.popLast() ?? Stroke()
            if fresh {
                strokes[chunk.id] = stroke
                layer.addSublayer(stroke.container)
            }
            if fresh || stroke.curves != chunk.curves {
                stroke.curves = chunk.curves
                let globalPath = CGMutablePath()
                for (index, curve) in chunk.curves.enumerated() {
                    if index == 0 || globalPath.currentPoint != curve.start { globalPath.move(to: curve.start) }
                    globalPath.addQuadCurve(to: curve.end, control: curve.control)
                }
                let box = globalPath.boundingBoxOfPath.insetBy(dx: -14, dy: -14)
                guard !box.isNull, !box.isInfinite, box.width > 0, box.height > 0 else { continue }
                stroke.container.frame = box
                var offset = CGAffineTransform(translationX: -box.minX, y: -box.minY)
                let localPath = globalPath.copy(using: &offset)
                let scale = NSScreen.main?.backingScaleFactor ?? 2
                stroke.container.shouldRasterize = true
                stroke.container.rasterizationScale = scale
                for shape in [stroke.contrast, stroke.core] {
                    shape.frame = stroke.container.bounds
                    shape.contentsScale = scale
                    shape.path = localPath
                }
                stroke.contrast.strokeColor = NSColor.black.withAlphaComponent(0.22).cgColor
                stroke.contrast.lineWidth = 2.9
                stroke.contrast.shadowColor = NSColor.black.cgColor
                stroke.contrast.shadowOpacity = 0.15
                stroke.contrast.shadowRadius = 1.25
                stroke.contrast.shadowOffset = CGSize(width: 0, height: 0.5)
                stroke.contrast.shadowPath = localPath?.copy(strokingWithWidth: 2.9, lineCap: .round, lineJoin: .round, miterLimit: 1)
                stroke.core.strokeColor = NSColor(white: 0.98, alpha: 1).cgColor
                stroke.core.lineWidth = 1.8
                stroke.core.shadowColor = NSColor.white.cgColor
                stroke.core.shadowRadius = 3.5
                stroke.core.shadowOffset = .zero
                stroke.core.shadowPath = localPath?.copy(strokingWithWidth: 1.8, lineCap: .round, lineJoin: .round, miterLimit: 1)
            }
            let glowOpacity: Float = reducedMotion ? 0 : 0.30
            if stroke.core.shadowOpacity != glowOpacity { stroke.core.shadowOpacity = glowOpacity }
            if animated {
                if fresh || !stroke.animated {
                    stroke.container.opacity = 0
                    let animation = CAKeyframeAnimation(keyPath: "opacity")
                    animation.values = [1, 1, 0]
                    animation.keyTimes = [0, NSNumber(value: GestureTrail.linger / GestureTrail.lifetime), 1]
                    animation.duration = GestureTrail.lifetime
                    animation.beginTime = stroke.container.convertTime(CACurrentMediaTime(), from: nil) - max(0, now - chunk.born)
                    animation.timingFunctions = [.init(name: .linear), .init(controlPoints: Float(1.0 / 3), 0, Float(2.0 / 3), 1)]
                    animation.fillMode = .backwards
                    stroke.container.add(animation, forKey: "trail-fade")
                }
            } else {
                stroke.container.removeAnimation(forKey: "trail-fade")
                stroke.container.opacity = Float(GestureTrail.opacity(age: now - chunk.born))
            }
            stroke.animated = animated
        }
    }

    func clear() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        strokes.values.forEach { $0.container.removeFromSuperlayer() }
        strokes.removeAll()
        recycled.removeAll()
        CATransaction.commit()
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
