import AppKit
import Foundation
import UniformTypeIdentifiers

/// The user's artwork is ordinary window content, never a temporary screen
/// annotation. This window is created only by an explicit canvas tool call.
@MainActor
final class DrawingWorkspace: NSObject, NSWindowDelegate {
    static let shared = DrawingWorkspace()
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
    var hasDocument: Bool { window != nil }
    private(set) var revision = 0
    var shapeCount: Int { document.shapes.count }
    var isVisible: Bool { window?.isVisible == true && window?.isMiniaturized == false }

    func perform(_ arguments: [String: Any]) async throws -> String {
        try Task.checkCancellation()
        guard let action = arguments["action"] as? String else {
            throw CanvasValidationError.invalid("action must be create, add, clear, undo, inspect or reveal.")
        }
        var added = 0
        var duration: TimeInterval = 0
        switch action {
        case "create":
            let shapes: [CanvasShape]
            if let value = arguments["shapes"] {
                if let array = value as? [Any], array.isEmpty { shapes = [] }
                else { shapes = try CanvasShape.parseBatch(value) }
            } else { shapes = [] }
            let newTitle = try Self.validatedTitle(arguments["title"])
            // Validate the whole request before replacing unsaved artwork.
            let changed = !hasDocument || document.shapes != shapes || title != newTitle
            try document.replace(with: shapes)
            title = newTitle
            makeWindowIfNeeded()
            if changed { revision += 1 }
            window?.title = "Doppiko — " + title
            duration = canvas?.setShapes(document.shapes, animatingFrom: 0) ?? 0
            added = shapes.count
        case "add":
            guard window != nil else { throw CanvasValidationError.invalid("Create a drawing workspace first.") }
            let shapes = try CanvasShape.parseBatch(arguments["shapes"])
            let previousCount = document.shapes.count
            try document.add(shapes)
            revision += 1
            duration = canvas?.setShapes(document.shapes, animatingFrom: previousCount) ?? 0
            added = shapes.count
        case "clear":
            guard window != nil else { throw CanvasValidationError.invalid("No drawing workspace is open.") }
            clear()
        case "undo":
            guard window != nil else { throw CanvasValidationError.invalid("No drawing workspace is open.") }
            undo()
        case "inspect", "reveal":
            guard hasDocument else { throw CanvasValidationError.invalid("No drawing workspace is open.") }
        default:
            throw CanvasValidationError.invalid("action must be create, add, clear, undo, inspect or reveal.")
        }
        if action != "inspect" { revealWindow() }
        refreshControls()
        if duration > 0 {
            do { try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000)) }
            catch { canvas?.finishAnimation(); throw error }
        }
        try Task.checkCancellation()
        if action != "inspect" {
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
        undoButton?.isEnabled = document.canUndo
        clearButton?.isEnabled = !document.shapes.isEmpty
        countLabel?.stringValue = "\(document.shapes.count) · 1000 × 700"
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
    private struct Entry {
        let shape: CanvasShape
        let startedAt: TimeInterval
        let duration: TimeInterval
    }
    private var entries: [Entry] = []
    private var animationTimer: Timer?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    @discardableResult func setShapes(_ shapes: [CanvasShape], animatingFrom index: Int? = nil) -> TimeInterval {
        animationTimer?.invalidate(); animationTimer = nil
        let now = ProcessInfo.processInfo.systemUptime
        let profile = DoppikoUserProfile.load()
        let reducedMotion = profile.motion.reducesMotion
            || UserDefaults.standard.bool(forKey: "doppiko.reducedMotion")
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || ProcessInfo.processInfo.isLowPowerModeEnabled
        let scale = profile.motion.durationScale
        entries = shapes.enumerated().map { offset, shape in
            let animated = !reducedMotion && index.map { offset >= $0 } == true
            let delay = animated ? min(1.8, Double(offset - (index ?? 0)) * 0.045) * scale : 0
            return Entry(shape: shape, startedAt: animated ? now + delay : now - 1, duration: animated ? 0.24 * scale : 0)
        }
        let duration = max(0, (entries.map { $0.startedAt + $0.duration }.max() ?? now) - now)
        if duration > 0 {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.needsDisplay = true
                    let now = ProcessInfo.processInfo.systemUptime
                    if self.entries.allSatisfy({ $0.startedAt + $0.duration <= now }) {
                        self.animationTimer?.invalidate(); self.animationTimer = nil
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
        entries = entries.map { Entry(shape: $0.shape, startedAt: 0, duration: 0) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.93, alpha: 1).setFill(); bounds.fill()
        let scale = min(bounds.width / 1000, bounds.height / 700)
        let rect = CGRect(x: (bounds.width - 1000 * scale) / 2,
                          y: (bounds.height - 700 * scale) / 2,
                          width: 1000 * scale, height: 700 * scale)
        let now = ProcessInfo.processInfo.systemUptime
        let shapes = entries.map { entry -> (CanvasShape, Double) in
            let raw = entry.duration == 0 ? 1 : min(1, max(0, (now - entry.startedAt) / entry.duration))
            return (entry.shape, raw * raw * (3 - 2 * raw))
        }
        CanvasRenderer.draw(shapes, in: rect)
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
                context.setAlpha(progress)
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: shape.fontSize, weight: .medium),
                    .foregroundColor: shape.fill.map(color) ?? NSColor.clear
                ]
                if let stroke = shape.stroke {
                    attributes[.strokeColor] = color(stroke)
                    attributes[.strokeWidth] = (shape.fill == nil ? 1.0 : -1.0) * shape.strokeWidth / shape.fontSize * 100
                }
                NSAttributedString(string: shape.text, attributes: attributes).draw(
                    with: CGRect(x: shape.x, y: shape.y, width: shape.width, height: shape.height),
                    options: [.usesLineFragmentOrigin, .usesFontLeading])
            } else {
                let points = outline(shape)
                if let fill = shape.fill {
                    let path = CGMutablePath()
                    if let first = points.first {
                        path.move(to: CGPoint(x: first.x, y: first.y))
                        for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.x, y: point.y)) }
                        path.closeSubpath()
                    }
                    context.setFillColor(color(fill).withAlphaComponent(progress).cgColor)
                    context.addPath(path); context.fillPath()
                }
                if let stroke = shape.stroke {
                    context.setStrokeColor(color(stroke).cgColor)
                    context.setLineWidth(shape.strokeWidth)
                    context.setLineCap(.round); context.setLineJoin(.round)
                    context.addPath(partialPath(points, progress: progress))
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

    private static func outline(_ shape: CanvasShape) -> [CanvasShape.Point] {
        switch shape.kind {
        case .path:
            if shape.closed, let first = shape.points.first { return shape.points + [first] }
            return shape.points
        case .rect:
            return [(shape.x, shape.y), (shape.x + shape.width, shape.y),
                    (shape.x + shape.width, shape.y + shape.height), (shape.x, shape.y + shape.height),
                    (shape.x, shape.y)].map { .init(x: $0.0, y: $0.1) }
        case .ellipse:
            return (0...80).map { index in
                let angle = Double(index) / 80 * 2 * Double.pi - Double.pi / 2
                return .init(x: shape.x + shape.width / 2 + cos(angle) * shape.width / 2,
                             y: shape.y + shape.height / 2 + sin(angle) * shape.height / 2)
            }
        case .text: return []
        }
    }

    private static func partialPath(_ points: [CanvasShape.Point], progress: Double) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: CGPoint(x: first.x, y: first.y))
        let lengths = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        var remaining = lengths.reduce(0, +) * progress
        for index in lengths.indices {
            let start = points[index], end = points[index + 1], length = lengths[index]
            if length <= remaining {
                path.addLine(to: CGPoint(x: end.x, y: end.y)); remaining -= length
            } else {
                let fraction = length > 0 ? remaining / length : 0
                path.addLine(to: CGPoint(x: start.x + (end.x - start.x) * fraction,
                                        y: start.y + (end.y - start.y) * fraction))
                break
            }
        }
        return path
    }
}
