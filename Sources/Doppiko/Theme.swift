import AppKit
import CoreText
import SwiftUI

/// Quiet monochrome native controls. Legacy tokens stay available to older
/// internal views; the working interface uses matte surfaces and simple text.
enum DoppikoTheme {
    static let canvas = Color(hex: 0x0b0b0b)
    static let paper = Color(hex: 0x171717)
    static let ink = Color(hex: 0xf2f2f2)
    static let white = Color.white
    static let muted = Color(hex: 0xa5a5a5)
    static let secondary = muted
    static let tertiary = Color(hex: 0x858585)
    static let smoke = Color(hex: 0xa5a5a5)
    static let line = Color.white.opacity(0.065)
    static let frost = Color.white.opacity(0.065)
    static let violet = Color(hex: 0x6b62f2)
    // Compatibility aliases for native state views; never introduce a hue.
    static let green = ink
    static let lime = frost
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.86)

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func display(_ size: CGFloat) -> Font {
        .system(size: size, weight: .medium, design: .default)
    }

    static func brand(_ size: CGFloat) -> Font {
        .system(size: size, weight: .semibold, design: .rounded)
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
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(DoppikoTheme.font(13, weight: .medium))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .foregroundStyle(primary ? DoppikoTheme.paper : DoppikoTheme.ink)
            .background(primary ? Color.white : Color.white.opacity(configuration.isPressed ? 0.095 : 0.055), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 32
    var action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .regular))
                .frame(width: size, height: size)
                .background(hovering ? Color.white.opacity(0.065) : .clear, in: Circle())
                .contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(hovering ? DoppikoTheme.ink : DoppikoTheme.muted)
            .help(label).accessibilityLabel(label).onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

struct ShortcutBadge: View {
    var label = "⌥ Space"
    var body: some View {
        Text(label).font(.system(size: 11, weight: .regular, design: .monospaced))
            .foregroundStyle(DoppikoTheme.secondary).padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// A single, quiet Doppiko mark. Its small changes follow real interaction
/// states rather than a simulated sound meter or decorative particle loop.
struct DoppikoDropMark: View {
    var size: CGFloat = 22
    var active = false
    var reducedMotion = false
    /// A measured microphone level, supplied only by the listening capsule.
    /// Ordinary brand marks and offline previews keep the default zero.
    var level: Double = 0
    @State private var hovered = false

    private var signal: CGFloat {
        guard active, !reducedMotion, level.isFinite else { return 0 }
        return CGFloat(min(1, max(0, level)))
    }

    var body: some View {
        DoppikoDropShape(phase: active ? 0.8 + Double(signal) * 0.45 : hovered && !reducedMotion ? -0.3 : 0)
            .fill(LinearGradient(colors: [Color.white, Color(white: 0.79)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size * 0.8, height: size)
            .rotationEffect(.degrees(active ? -8 + Double(signal) * 2 : hovered && !reducedMotion ? 5 : 0))
            .scaleEffect(x: max(hovered && !reducedMotion ? 1.045 : 1, 1 + signal * 0.022),
                         y: max(hovered && !reducedMotion ? 1.045 : 1, 1 + signal * 0.05))
            .animation(reducedMotion ? nil : DoppikoTheme.spring, value: active)
            .animation(reducedMotion ? nil : DoppikoTheme.spring, value: hovered)
            .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: signal)
            .onHover { hovered = $0 }
            .accessibilityHidden(true)
    }
}

private struct DoppikoDropShape: Shape {
    var phase: Double
    var animatableData: Double { get { phase } set { phase = newValue } }

    func path(in rect: CGRect) -> Path {
        let shift = CGFloat(phase) * 0.055
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height) }
        var path = Path()
        path.move(to: point(0.55 + shift, 0.02))
        path.addCurve(to: point(0.96, 0.64), control1: point(0.56 + shift, 0.27), control2: point(0.94, 0.39))
        path.addCurve(to: point(0.5, 0.99), control1: point(1.0, 0.85), control2: point(0.78, 0.99))
        path.addCurve(to: point(0.04, 0.65), control1: point(0.22, 0.99), control2: point(0.01, 0.85))
        path.addCurve(to: point(0.55 + shift, 0.02), control1: point(0.05, 0.42), control2: point(0.4 + shift, 0.27))
        path.closeSubpath()
        return path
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
