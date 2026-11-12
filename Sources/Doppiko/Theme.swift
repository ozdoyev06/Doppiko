import AppKit
import CoreText
import SwiftUI

/// Quiet monochrome native controls. Legacy tokens stay available to older
/// internal views; the working interface uses matte surfaces and simple text.
enum DoppikoTheme {
    static let canvas = Color(hex: 0x0a0a0a)
    static let paper = Color(hex: 0x161616)
    static let ink = Color(hex: 0xededed)
    static let white = Color.white
    static let muted = Color(hex: 0xc2c2c2)
    static let secondary = muted
    static let tertiary = Color(hex: 0x686868)
    static let smoke = Color(hex: 0xb2b2b2)
    static let line = Color(hex: 0xe5e5e5).opacity(0.14)
    static let frost = Color(hex: 0xd4d4d4).opacity(0.10)
    static let violet = Color(hex: 0x6b62f2)
    // Compatibility aliases for native state views; never introduce a hue.
    static let green = ink
    static let lime = frost
    static let spring = Animation.spring(response: 0.38, dampingFraction: 0.88)

    static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let name: String
        if weight == .medium { name = "Inter-Medium" }
        else if weight == .semibold || weight == .bold { name = "Inter-SemiBold" }
        else { name = "Inter-Regular" }
        return Font.custom(name, size: size)
    }

    static func display(_ size: CGFloat) -> Font {
        Font.custom("Geist-Medium", size: size)
    }

    static func brand(_ size: CGFloat) -> Font {
        Font.custom("DMSans-Medium", size: size)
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
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(DoppikoTheme.line, lineWidth: 1))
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
            .padding(.horizontal, 12).padding(.vertical, 8)
            .foregroundStyle(primary ? DoppikoTheme.paper : DoppikoTheme.ink)
            .background(primary ? Color.white : Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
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
                .background(hovering ? Color.white.opacity(0.07) : .clear, in: Capsule())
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
            .background(Color.white.opacity(0.035), in: Capsule())
            .overlay(Capsule().strokeBorder(DoppikoTheme.line, lineWidth: 1))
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
