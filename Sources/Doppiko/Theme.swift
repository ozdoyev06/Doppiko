import AppKit
import CoreText
import SwiftUI

/// Inactive windows and nonactivating panels must deliver the first click to
/// their SwiftUI controls. AppKit still performs ordinary hit testing; no
/// synthetic event is posted and disabled controls remain disabled.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Light paper in the workspace, warm ink in the floating desktop panel.
enum DoppikoTheme {
    static let canvas = adaptive(0xffffff, 0x0b0c0f)
    static let paper = adaptive(0xffffff, 0x14161c)
    static let sidebar = adaptive(0xf6f6f8, 0x111318)
    static let ink = adaptive(0x0a0a0b, 0xf2f3f6)
    static let muted = adaptive(0x3b3c42, 0xc5c7cf)
    static let secondary = muted
    static let tertiary = adaptive(0x6a6c74, 0x8e919b)
    static let smoke = muted
    static let line = ink.opacity(0.12)
    static let frost = ink.opacity(0.065)
    static let accent = adaptive(0x2f4dff, 0xa3b2ff)
    static let violet = accent
    static let white = Color.white

    private static func adaptive(_ day: UInt32, _ night: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
    static let green = ink
    static let lime = frost
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.86)

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func display(_ size: CGFloat) -> Font {
         .system(size: size, weight: .regular, design: .serif)
    }

    static func brand(_ size: CGFloat) -> Font {
         .system(size: size, weight: .regular, design: .serif)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255,
                  green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

/// Fonts are registered for this process only, never installed on the Mac.
enum DoppikoFonts {
    static func register() {
        var directories = [Bundle.main.resourceURL].compactMap { $0 }
        if let main = Bundle.main.resourceURL {
            directories += [main.appendingPathComponent("Doppiko_Doppiko.bundle/Resources"),
                            main.appendingPathComponent("Doppiko_Doppiko.bundle")]
        }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        directories += [executable.appendingPathComponent("Doppiko_Doppiko.bundle/Resources"),
                        executable.appendingPathComponent("Doppiko_Doppiko.bundle")]
        directories.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources/Fonts"))
        var registered = Set<String>()
        for directory in directories {
            guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in enumerator where ["ttf", "otf"].contains(url.pathExtension.lowercased()) {
                guard registered.insert(url.path).inserted else { continue }
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }
}

struct NativeFrost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .withinWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) { }
}

struct DimensionGlass: View {
    var radius: CGFloat = 24
    var opacity: Double = 1
    var body: some View {
        ZStack {
            NativeFrost()
            DoppikoTheme.paper.opacity(0.76 * opacity)
            DoppikoTheme.frost.opacity(0.35 * opacity)
        }
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .allowsHitTesting(false)
    }
}

struct DuskWash: View {
    var body: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0), .init(color: .clear, location: 0.40),
            .init(color: DoppikoTheme.violet.opacity(0.565), location: 0.50),
            .init(color: .clear, location: 0.60), .init(color: .clear, location: 1)
        ], startPoint: .leading, endPoint: .trailing).allowsHitTesting(false)
    }
}

struct HorizonBackground: View {
    var body: some View {
        LinearGradient(stops: [
            .init(color: Color(hex: 0xc88651), location: 0),
            .init(color: Color(hex: 0xa96766), location: 0.30),
            .init(color: Color(hex: 0x5868a4), location: 0.58),
            .init(color: Color(hex: 0x264888), location: 0.80),
            .init(color: Color(hex: 0x14243f), location: 1)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
        .overlay(Color.black.opacity(0.14))
        .allowsHitTesting(false)
    }
}

struct Surface: ViewModifier {
    var radius: CGFloat = 24
    func body(content: Content) -> some View {
        content.background(DimensionGlass(radius: radius))
    }
}

extension View {
    func surface(radius: CGFloat = 24) -> some View { modifier(Surface(radius: radius)) }
}

struct DoppikoButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @Environment(\.doppikoMotionScale) private var motionScale
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(DoppikoTheme.font(13, weight: .medium))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .foregroundStyle(primary ? DoppikoTheme.paper : DoppikoTheme.ink)
            .background(primary ? DoppikoTheme.ink : DoppikoTheme.ink.opacity(configuration.isPressed ? 0.095 : 0.055), in: Capsule())
            .scaleEffect(configuration.isPressed && !systemReducedMotion && motionScale > 0 ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(systemReducedMotion || motionScale == 0 ? nil : .easeOut(duration: 0.15 * motionScale), value: configuration.isPressed)
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 32
    var action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @Environment(\.doppikoMotionScale) private var motionScale
    var body: some View {
        Button(action: action) {
            Group { if let role = DoppikoIcon.control(named: symbol) { DeskGlyph(role: role).frame(width: 15, height: 15) } else { Image(systemName: symbol) } }.font(.system(size: 13, weight: .regular, design: .rounded))
                .symbolRenderingMode(.monochrome)
                .frame(width: size, height: size)
                .background(DoppikoTheme.ink.opacity(hovering ? 0.15 : 0.048), in: Circle())
                .contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(hovering ? DoppikoTheme.ink : DoppikoTheme.muted)
            .help(label).accessibilityLabel(label).onHover { hovering = $0 }
            .animation(systemReducedMotion || motionScale == 0 ? nil : .easeOut(duration: 0.15 * motionScale), value: hovering)
    }
}

struct ShortcutBadge: View {
    var label = "⌥ Space"
    var body: some View {
        Text(label).font(.system(size: 11, weight: .regular, design: .monospaced))
            .foregroundStyle(DoppikoTheme.secondary).padding(.horizontal, 10).padding(.vertical, 6)
            .background(DoppikoTheme.ink.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

struct SectionHeading: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(DoppikoTheme.display(36)).tracking(-1.26)
            if let subtitle { Text(subtitle).font(DoppikoTheme.font(14)).lineSpacing(5).foregroundStyle(DoppikoTheme.secondary) }
        }.foregroundStyle(DoppikoTheme.ink)
    }
}

private struct DoppikoMotionScaleKey: EnvironmentKey { static let defaultValue: Double = 1 }
private struct DoppikoDepthEnabledKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var doppikoDepthEnabled: Bool {
        get { self[DoppikoDepthEnabledKey.self] }
        set { self[DoppikoDepthEnabledKey.self] = newValue }
    }
    var doppikoMotionScale: Double {
        get { self[DoppikoMotionScaleKey.self] }
        set { self[DoppikoMotionScaleKey.self] = newValue }
    }
}


/// Keep the app monochrome without removing keyboard navigation. SwiftUI
/// focus effects are disabled; editable fields use a quiet surface change.
/// Native field-editor accents are updated only on focus/selection events.
private struct NeutralControls: ViewModifier {
    func body(content: Content) -> some View {
        content.focusEffectDisabled().tint(DoppikoTheme.accent).accentColor(DoppikoTheme.accent)
            .background(NeutralTextFocus().frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true))
    }
}

extension View {
    func doppikoNeutralControls() -> some View { modifier(NeutralControls()) }
}

private struct NeutralTextFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> FocusObserver { FocusObserver() }
    func updateNSView(_ nsView: FocusObserver, context: Context) { nsView.applyAccent() }

    final class FocusObserver: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            for name in [NSControl.textDidBeginEditingNotification, NSTextView.didChangeSelectionNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(editingChanged(_:)), name: name, object: nil)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(editingChanged(_:)),
                name: NSWindow.didBecomeKeyNotification, object: window)
            applyAccent()
        }
        deinit { NotificationCenter.default.removeObserver(self) }
        @objc private func editingChanged(_ note: Notification) {
            if let view = note.object as? NSView, view.window !== window { return }
            if let control = note.object as? NSControl {
                if control.focusRingType != .none { control.focusRingType = .none }
                if let cell = control.cell, cell.focusRingType != .none { cell.focusRingType = .none }
            }
            DispatchQueue.main.async { [weak self] in self?.applyAccent() }
        }
        func applyAccent() {
            guard let text = window?.firstResponder as? NSTextView else { return }
            if text.focusRingType != .none { text.focusRingType = .none }
            let caret = NSColor.labelColor
            if text.insertionPointColor != caret { text.insertionPointColor = caret }
            let background = NSColor.systemBrown.withAlphaComponent(0.30)
            if text.selectedTextAttributes[.backgroundColor] as? NSColor != background {
                text.selectedTextAttributes = [.backgroundColor: background, .foregroundColor: NSColor.labelColor]
            }
        }
    }
}
