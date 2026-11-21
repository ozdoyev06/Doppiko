import SwiftUI

/// A matte graphite backdrop gives the translucent controls something to sample.
struct WorkspaceBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var body: some View {
        ZStack {
            DoppikoTheme.canvas
            if !opaque {
                LinearGradient(colors: [Color(hex: 0x20252a), Color(hex: 0x101216), Color(hex: 0x0b0c0f)],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
                RadialGradient(colors: [Color(hex: 0x737779).opacity(0.16), .clear],
                               center: UnitPoint(x: 0.56, y: 0.42), startRadius: 0, endRadius: 280)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Shared glass recipe for Sonoma and later. Reflections are drawn only on the
/// surface, so labels and hit regions keep their normal contrast and geometry.
struct WorkspaceGlass: View {
    var radius: CGFloat = 24
    var polished = false
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        ZStack {
            if opaque {
                shape.fill(Color(hex: polished ? 0x393c41 : 0x24272b))
            } else {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color(hex: 0x141619).opacity(polished ? 0.35 : 0.57))
                shape.fill(LinearGradient(colors: [.white.opacity(polished ? 0.15 : 0.055), .clear,
                                                   .white.opacity(polished ? 0.045 : 0.015)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(polished ? 0.32 : 0.12),
                    .white.opacity(0.025), .white.opacity(0.085)], startPoint: .topLeading, endPoint: .bottomTrailing),
                                   lineWidth: 0.65)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// A single, tactile voice control. The highlight responds only to interaction.
struct VoiceLens: View {
    @ObservedObject var model: AppModel
    var compact = false
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    private var listening: Bool { model.mode == .listening }
    private var label: String {
        listening ? model.ui("Send recording", "Отправить запись") :
            model.isBusy ? model.ui("Stop", "Остановить") : model.ui("Speak to Doppiko", "Сказать Doppiko")
    }

    var body: some View {
        let size: CGFloat = compact ? 64 : 112
        Button {
            if listening { model.finishListening() }
            else if model.isBusy { model.stop() }
            else { model.startListening(autoFinish: false) }
        } label: {
            ZStack {
                Circle().fill(opaque ? Color(hex: 0x393d42) : Color(hex: 0x191d22))
                if !opaque {
                    Circle().fill(RadialGradient(stops: [.init(color: .white.opacity(0.30), location: 0),
                        .init(color: .white.opacity(0.08), location: 0.35), .init(color: .clear, location: 0.78)],
                        center: UnitPoint(x: hover ? 0.40 : 0.24, y: 0.04), startRadius: 1, endRadius: size))
                    Circle().inset(by: 2.2).strokeBorder(AngularGradient(colors: [.white.opacity(0.02),
                        Color(hex: 0xb6c7d2).opacity(0.53), .clear, .white.opacity(0.05),
                        .white.opacity(0.76), .white.opacity(0.02)], center: .center), lineWidth: size * 0.055)
                        .blur(radius: 1.65)
                    Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.77), .white.opacity(0.05),
                        .white.opacity(0.34)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.85)
                }
                Image(systemName: listening ? "arrow.up" : model.isBusy ? "stop.fill" : "mic.fill")
                    .font(.system(size: size * 0.32, weight: .medium))
                    .foregroundStyle(Color(hex: 0xf1f0ed))
            }
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.21), radius: compact ? 5 : 13, y: compact ? 3 : 8)
            .scaleEffect(hover && !systemReduced && !model.reducedMotion ? 1.035 : 1)
            .contentShape(Circle())
        }.buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(label + " · " + model.activationChord.displayName)
        .accessibilityLabel(label)
        .animation(systemReduced || model.reducedMotion ? nil : .spring(response: 0.32, dampingFraction: 0.85), value: hover)
    }
}
