import AppKit
import Foundation
import UniformTypeIdentifiers

/// The user's artwork is ordinary window content, never a temporary screen
/// annotation. This window is created only by an explicit canvas tool call.
@MainActor
final class DrawingWorkspace: NSObject, NSWindowDelegate {
    static let shared = DrawingWorkspace()
    /// Reports only the visible drawing nib. Receivers must treat this as
    /// presentation, never as permission to inject desktop mouse events.
    var onCursorUpdate: ((CanvasDrawingCursorSample?) -> Void)?
    private var document = CanvasDocument()
    private var window: NSWindow?
    private var canvas: DrawingCanvasView?
    private var undoButton: NSButton?
    private var clearButton: NSButton?
    private var countLabel: NSTextField?
    private var saveButton: NSButton?
    private var language: AppLanguage { DoppikoUserProfile.load().language }
    private func t(_ en: String, _ ru: String) -> String { language.text(en, ru) }
    private var title = "Drawing"

    /// A minimized or covered window still owns an editable document and can
    /// provide its exact rendered artwork for model verification.
    private(set) var hasDocument = false
    private var draftPreview: (owner: UUID, wasVisible: Bool, wasMiniaturized: Bool, shown: [CanvasShape])?
    private(set) var revision = 0
    var shapeCount: Int { document.shapes.count }
    var renderedCursorFrames: Int { canvas?.renderedCursorFrames ?? 0 }
    var isVisible: Bool { window?.isVisible == true && window?.isMiniaturized == false }

    private var animationDeadline: TimeInterval = 0

    func waitForPresentation() async throws {
        let remaining = animationDeadline - ProcessInfo.processInfo.systemUptime
        if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
    }

    func preview(_ shapes: [CanvasShape], for owner: UUID) {
        guard !shapes.isEmpty else { return }
        if let draft = draftPreview, draft.owner != owner { discardPreview(for: draft.owner) }
        if draftPreview == nil {
            draftPreview = (owner, isVisible, window?.isMiniaturized == true, [])
            makeWindowIfNeeded()
            window?.title = t("Doppiko — Drawing…", "Doppiko — Рисую…")
            revealWindow()
        }
        guard let shown = draftPreview?.shown, shown != shapes else { return }
        if !shown.isEmpty && shapes.starts(with: shown) && ProcessInfo.processInfo.systemUptime < animationDeadline { return }
        let from = shapes.starts(with: shown) ? shown.count : 0
        canvas?.holdsNib = true
        let duration = canvas?.setShapes(shapes, animatingFrom: from) ?? 0
        draftPreview?.shown = shapes
        animationDeadline = ProcessInfo.processInfo.systemUptime + duration
        refreshControls()
    }

    func discardPreview(for owner: UUID) {
        guard let draft = draftPreview, draft.owner == owner else { return }
        draftPreview = nil
        canvas?.holdsNib = false
        _ = canvas?.setShapes(document.shapes)
        animationDeadline = 0
        window?.title = "Doppiko — " + title
        if draft.wasMiniaturized { window?.miniaturize(nil) }
        else if !draft.wasVisible { window?.orderOut(nil) }
        refreshControls()
    }

    func perform(_ arguments: [String: Any], verifyWhileAnimating: Bool = false, previewOwner: UUID? = nil) async throws -> String {
        try Task.checkCancellation()
        guard let action = arguments["action"] as? String else {
            throw CanvasValidationError.invalid("action must be create, add, clear, undo, inspect or reveal.")
        }
        if action != "inspect" { try await waitForPresentation() }
        var added = 0
        var duration: TimeInterval = 0
        switch action {
        case "create":
            let shapes = try CanvasShape.parseBatch(arguments["shapes"])
            let newTitle = try Self.validatedTitle(arguments["title"])
            // Validate the whole request before replacing unsaved artwork.
            let changed = !hasDocument || document.shapes != shapes || title != newTitle
            try document.replace(with: shapes)
            hasDocument = true
            let shown = draftPreview.flatMap { $0.owner == previewOwner ? $0.shown : nil } ?? []
            let painted = shapes.starts(with: shown) ? shown.count : 0
            draftPreview = nil
            canvas?.holdsNib = false
            title = newTitle
            makeWindowIfNeeded()
            if changed { revision += 1 }
            window?.title = "Doppiko — " + title
            revealWindow()
            if painted == shapes.count { canvas?.finishAnimation() }
            else { duration = canvas?.setShapes(document.shapes, animatingFrom: painted) ?? 0 }
            added = shapes.count
        case "add":
            guard hasDocument else { throw CanvasValidationError.invalid("Create a drawing workspace first.") }
            let shapes = try CanvasShape.parseBatch(arguments["shapes"])
            let previousCount = document.shapes.count
            try document.add(shapes)
            revision += 1
            revealWindow()
            duration = canvas?.setShapes(document.shapes, animatingFrom: previousCount) ?? 0
            added = shapes.count
        case "clear":
            guard hasDocument else { throw CanvasValidationError.invalid("No drawing workspace is open.") }
            clear()
        case "undo":
            guard hasDocument else { throw CanvasValidationError.invalid("No drawing workspace is open.") }
            undo()
        case "inspect", "reveal":
            guard hasDocument else { throw CanvasValidationError.invalid("No drawing workspace is open.") }
        default:
            throw CanvasValidationError.invalid("action must be create, add, clear, undo, inspect or reveal.")
        }
        if !["inspect", "create", "add"].contains(action) { revealWindow() }
        refreshControls()
        // The document is committed. Its exact PNG can be inspected by the
        // model while AppKit plays the strokes on the user's display.
        if duration > 0 {
            animationDeadline = ProcessInfo.processInfo.systemUptime + duration
            if !verifyWhileAnimating {
                do { try await waitForPresentation() }
                catch { canvas?.finishAnimation(); throw error }
            }
        }
        try Task.checkCancellation()
        if action != "inspect" && (!verifyWhileAnimating || duration == 0) {
            canvas?.finishAnimation()
            window?.displayIfNeeded()
        }
        let state: [String: Any] = [
            "action": action, "width": 1000, "height": 700,
            "shapeCount": document.shapes.count, "added": added,
            "undoAvailable": document.canUndo, "visible": isVisible,
            "minimized": window?.isMiniaturized == true,
            "onActiveSpace": window?.isOnActiveSpace == true,
            "windowPixelsVisible": window?.occlusionState.contains(.visible) == true,
            "verificationImageSource": "canvas_document",
            "revision": revision,
            "title": title, "saved": false
        ]
        let data = try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
        return String(data: data, encoding: .utf8) ?? "Drawing canvas ready."
    }

    /// Exact logical resolution, without toolbar, window frame or display scale.
    /// Merely obtaining PNG bytes never exports a file or uploads an image.
    func snapshotPNGData() throws -> Data {
        guard hasDocument else { throw CanvasValidationError.invalid("No drawing workspace is open.") }
        return try CanvasSnapshotRenderer.pngData(for: document.shapes)
    }

    /// Explicit QA export only. User exports go through the native save panel.
    func snapshotPNG(to url: URL) throws {
        try snapshotPNGData().write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        canvas?.finishAnimation()
        sender.miniaturize(nil)
        return false
    }

    func windowDidMiniaturize(_ notification: Notification) { canvas?.finishAnimation() }
    func windowDidResignKey(_ notification: Notification) { onCursorUpdate?(nil) }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if window?.occlusionState.contains(.visible) != true { onCursorUpdate?(nil) }
    }

    private func revealWindow() {
        guard let window else { return }
        // Ordering a miniaturized window front does not restore it. Every
        // explicit canvas operation reveals its result, including after Close.
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.unhide(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindowIfNeeded() {
        guard window == nil else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 744),
            styleMask: [.titled, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Doppiko — " + title
        window.minSize = NSSize(width: 640, height: 492)
        window.isReleasedWhenClosed = false
        // A drawing is a primary document in Stage Manager. Move it to the
        // current Space when explicitly requested, without making it an overlay.
        window.collectionBehavior = [.primary, .moveToActiveSpace]
        window.backgroundColor = .white
        window.appearance = NSAppearance(named: .darkAqua)
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.delegate = self
        window.identifier = NSUserInterfaceItemIdentifier("DoppikoDrawingWorkspace")
        window.setFrameAutosaveName("DoppikoDrawingWorkspace")

        let content = NSView()
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(calibratedWhite: 0.085, alpha: 1).cgColor
        let stack = NSStackView()
        stack.orientation = .horizontal; stack.spacing = 10
        let undo = button(t("Undo", "Отменить"), action: #selector(undoAction))
        undo.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil); undo.imagePosition = .imageLeading
        undo.toolTip = t("Undo last drawing step", "Отменить последний шаг рисунка")
        let clear = button(t("Clear", "Очистить"), action: #selector(clearAction))
        clear.image = NSImage(systemSymbolName: DoppikoIcon.trash.systemName, accessibilityDescription: nil); clear.imagePosition = .imageLeading
        let save = button(t("Save PNG…", "Сохранить PNG…"), action: #selector(saveAction))
        save.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil); save.imagePosition = .imageLeading
        let count = NSTextField(labelWithString: "1000 × 700")
        count.font = .systemFont(ofSize: 11)
        count.textColor = .secondaryLabelColor
        stack.addArrangedSubview(undo); stack.addArrangedSubview(clear)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.addArrangedSubview(spacer); stack.addArrangedSubview(count); stack.addArrangedSubview(save)
        let canvas = DrawingCanvasView()
        canvas.onCursorUpdate = { [weak self] sample in self?.onCursorUpdate?(sample) }
        [bar, canvas].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; content.addSubview($0) }
        stack.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview(stack)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 44),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            canvas.topAnchor.constraint(equalTo: bar.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        window.contentView = content
        window.center()
        self.window = window; self.canvas = canvas
        undoButton = undo; clearButton = clear; saveButton = save; countLabel = count
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .inline; button.isBordered = false; button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        return button
    }

    private func refreshControls() {
        undoButton?.isEnabled = draftPreview == nil && document.canUndo
        clearButton?.isEnabled = draftPreview == nil && !document.shapes.isEmpty
        saveButton?.isEnabled = draftPreview == nil && hasDocument
        countLabel?.stringValue = "\(draftPreview?.shown.count ?? document.shapes.count) · 1000 × 700"
        undoButton?.title = t("Undo", "Отменить"); clearButton?.title = t("Clear", "Очистить")
        saveButton?.title = t("Save PNG…", "Сохранить PNG…")
    }

    private func clear() {
        if !document.shapes.isEmpty { revision += 1 }
        document.clear(); _ = canvas?.setShapes(document.shapes)
        refreshControls()
    }

    private func undo() {
        if document.undo() { revision += 1 }
        _ = canvas?.setShapes(document.shapes)
        refreshControls()
    }

    @objc private func undoAction() { undo() }
    @objc private func clearAction() { clear() }
    @objc private func saveAction() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.title = t("Save drawing", "Сохранить рисунок")
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = title.replacingOccurrences(of: "/", with: "-") + ".png"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do { try self.snapshotPNG(to: url) }
            catch { NSAlert(error: error).beginSheetModal(for: window) }
        }
    }

    private static func validatedTitle(_ value: Any?) throws -> String {
        guard let value else { return DoppikoUserProfile.load().language.text("Drawing", "Рисунок") }
        guard let string = value as? String, string.count <= 80 else {
            throw CanvasValidationError.invalid("title must be a string of at most 80 characters.")
        }
        let title = string.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? DoppikoUserProfile.load().language.text("Drawing", "Рисунок") : title
    }
}

/// Render the completed document rather than capturing its window. This works
/// without a display, during animation, or while another app covers the canvas.
@MainActor
enum CanvasSnapshotRenderer {
    static func pngData(for shapes: [CanvasShape]) throws -> Data {
        let width = Int(CanvasShape.width), height = Int(CanvasShape.height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CanvasValidationError.invalid("Unable to render the drawing.")
        }
        cg.translateBy(x: 0, y: CGFloat(height))
        cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        CanvasRenderer.draw(shapes.map { ($0, 1.0) },
                            in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = cg.makeImage(),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CanvasValidationError.invalid("Unable to encode the drawing.")
        }
        return data
    }
}

@MainActor
private final class DrawingCanvasView: NSView {
    var onCursorUpdate: ((CanvasDrawingCursorSample?) -> Void)?
    private var shapes: [CanvasShape] = []
    private var timeline = CanvasAnimationTimeline(shapes: [], animatingFrom: nil, reducedMotion: true)
    private var presentation = CanvasAnimationFrame(progress: [], activeShapeIndex: nil, cursorPoint: nil, isDrawing: false)
    private var startedAt: TimeInterval = 0
    private var animationTimer: Timer?
    var holdsNib = false
    private let nibView = AIPointerView(frame: .zero)
    private var nibPreferences = AICursorPreferences()
    private(set) var renderedCursorFrames = 0
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    @discardableResult func setShapes(_ shapes: [CanvasShape], animatingFrom index: Int? = nil) -> TimeInterval {
        animationTimer?.invalidate(); animationTimer = nil
        onCursorUpdate?(nil)
        self.shapes = shapes
        if nibView.superview == nil { addSubview(nibView) }
        nibView.isHidden = true
        if (index ?? 0) == 0 { renderedCursorFrames = 0 }
        if let data = UserDefaults.standard.data(forKey: "doppiko.cursorPreferences.v1"),
           let preferences = try? JSONDecoder().decode(AICursorPreferences.self, from: data) { nibPreferences = preferences }
        window?.contentView?.layoutSubtreeIfNeeded()
        startedAt = ProcessInfo.processInfo.systemUptime
        let profile = DoppikoUserProfile.load()
        let reducedMotion = profile.motion.reducesMotion
            || UserDefaults.standard.bool(forKey: "doppiko.reducedMotion")
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let textEnds = Dictionary(uniqueKeysWithValues: shapes.indices.compactMap { index -> (Int, CGPoint)? in
            shapes[index].kind == .text ? (index, CanvasRenderer.textCursorPoint(for: shapes[index], progress: 1)) : nil
        })
        timeline = CanvasAnimationTimeline(shapes: shapes, animatingFrom: index,
                                           reducedMotion: reducedMotion, durationScale: profile.motion.durationScale,
                                           textEndPoints: textEnds)
        presentation = timeline.frame(at: 0)
        let duration = timeline.duration
        if duration > 0 {
            publishCursor()
            let timer = Timer(timeInterval: CanvasPresentationPolicy.frameInterval(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled), repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let elapsed = ProcessInfo.processInfo.systemUptime - self.startedAt
                    self.presentation = self.timeline.frame(at: min(elapsed, self.timeline.duration.nextDown))
                    self.needsDisplay = true
                    self.publishCursor()
                    if elapsed >= self.timeline.duration {
                        if self.holdsNib {
                            self.presentation = self.timeline.frame(at: .infinity)
                            self.animationTimer?.invalidate(); self.animationTimer = nil
                        } else { self.finishAnimation() }
                    }
                }
            }
            animationTimer = timer; RunLoop.main.add(timer, forMode: .common)
        }
        needsDisplay = true
        return duration
    }

    func finishAnimation() {
        animationTimer?.invalidate(); animationTimer = nil
        presentation = timeline.frame(at: .infinity)
        nibView.isHidden = true
        onCursorUpdate?(nil)
        needsDisplay = true
    }

    private func publishCursor() {
        guard let window, window.isVisible, !window.isMiniaturized,
              !isHiddenOrHasHiddenAncestor, let index = presentation.activeShapeIndex,
              let logical = presentation.cursorPoint else { nibView.isHidden = true; onCursorUpdate?(nil); return }
        // Glyph advance is measured with the same text layout used to paint
        // the visible prefix, rather than guessing from character count.
        let nib = presentation.isDrawing && shapes[index].kind == .text
            ? CanvasRenderer.textCursorPoint(for: shapes[index], progress: presentation.progress[index]) : logical
        guard let point = CanvasViewGeometry.viewPoint(for: nib, bounds: bounds) else { onCursorUpdate?(nil); return }
        nibView.showCanvasNib(at: point, preferences: nibPreferences, drawing: presentation.isDrawing,
                              elapsed: CanvasPresentationPolicy.frameInterval(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled))
        let screen = window.convertPoint(toScreen: convert(point, to: nil))
        guard let quartz = CanvasViewGeometry.quartzPoint(fromAppKitScreen: screen,
            mainDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height) else { onCursorUpdate?(nil); return }
        onCursorUpdate?(.init(quartzPoint: quartz, isDrawing: presentation.isDrawing))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.93, alpha: 1).setFill(); bounds.fill()
        CanvasRenderer.draw(Array(zip(shapes, presentation.progress)), in: CanvasViewGeometry.drawingRect(in: bounds))
        if !nibView.isHidden, presentation.cursorPoint != nil { renderedCursorFrames += 1 }
    }
}

@MainActor
private enum CanvasRenderer {
    static func draw(_ shapes: [(CanvasShape, Double)], in rect: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState(); defer { context.restoreGState() }
        context.setFillColor(NSColor.white.cgColor); context.fill(rect)
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / 1000, y: rect.height / 700)
        context.setAllowsAntialiasing(true)
        for (shape, progress) in shapes where progress > 0 {
            context.saveGState()
            if shape.kind == .text {
                NSAttributedString(string: CanvasTextProgress.visibleText(shape.text, progress: progress),
                                   attributes: textAttributes(for: shape)).draw(
                    with: CGRect(x: shape.x, y: shape.y, width: shape.width, height: shape.height),
                    options: [.usesLineFragmentOrigin, .usesFontLeading])
            } else {
                let points = CanvasStrokeGeometry.outline(shape)
                if let fill = shape.fill {
                    let path = CGMutablePath()
                    if let first = points.first {
                        path.move(to: CGPoint(x: first.x, y: first.y))
                        for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.x, y: point.y)) }
                        path.closeSubpath()
                    }
                    // Trace the perimeter before laying in the fill. Shapes with
                    // only a fill still have a visible leading stroke under the nib.
                    let opacity = min(1, max(0, (progress - 0.72) / 0.28))
                    context.setFillColor(color(fill).withAlphaComponent(opacity).cgColor)
                    context.addPath(path); context.fillPath()
                }
                if let stroke = shape.stroke ?? (progress < 1 ? shape.fill : nil) {
                    context.setStrokeColor(color(stroke).cgColor)
                    context.setLineWidth(shape.strokeWidth)
                    context.setLineCap(.round); context.setLineJoin(.round)
                    let path = CGMutablePath()
                    let visible = CanvasStrokeGeometry.prefix(points, progress: progress)
                    if let first = visible.first {
                        path.move(to: first)
                        for point in visible.dropFirst() { path.addLine(to: point) }
                    }
                    context.addPath(path)
                    context.strokePath()
                }
            }
            context.restoreGState()
        }
    }

    private static func color(_ color: CanvasShape.Color) -> NSColor {
        let (r, g, b) = color.rgb
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    private static func textAttributes(for shape: CanvasShape) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: shape.fontSize, weight: .medium),
            .foregroundColor: shape.fill.map(color) ?? NSColor.clear
        ]
        if let stroke = shape.stroke {
            attributes[.strokeColor] = color(stroke)
            attributes[.strokeWidth] = (shape.fill == nil ? 1.0 : -1.0) * shape.strokeWidth / shape.fontSize * 100
        }
        return attributes
    }

    static func textCursorPoint(for shape: CanvasShape, progress: Double) -> CGPoint {
        let visible = CanvasTextProgress.visibleText(shape.text, progress: progress)
        guard !visible.isEmpty else { return CGPoint(x: shape.x, y: shape.y + shape.fontSize) }
        let storage = NSTextStorage(string: visible, attributes: textAttributes(for: shape))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: shape.width, height: shape.height))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout); layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(for: container)
        guard glyphs.length > 0 else { return CGPoint(x: shape.x, y: shape.y + shape.fontSize) }
        let last = layout.boundingRect(forGlyphRange: NSRange(location: glyphs.location + glyphs.length - 1, length: 1), in: container)
        return CGPoint(x: min(CanvasShape.width, shape.x + last.maxX),
                       y: min(CanvasShape.height, shape.y + last.maxY))
    }
}
