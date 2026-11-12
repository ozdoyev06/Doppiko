import SwiftUI

/// Scaled companion mark uses the same MIT-licensed Triangle shape as the
/// desktop cursor (farzaa/clicky, copyright 2026 Farza; bundled notice).
struct MascotView: View {
    var mode: CompanionMode = .idle
    var size: CGFloat = 120
    var reducedMotion = false
    @State private var floating = false
    @State private var hovered = false
    private let mark = DoppikoTheme.ink

    var body: some View {
        ZStack {
            ZStack {
                if mode != .idle {
                    Circle().stroke(DoppikoTheme.line, lineWidth: 1)
                        .frame(width: size * 0.88, height: size * 0.88)
                }
                ReferenceTriangle().fill(mark)
                    .frame(width: size * 0.63, height: size * 0.63)
                    .rotationEffect(.degrees(-35))
                if mode == .working {
                    Image(systemName: "sparkle").font(.system(size: size * 0.17, weight: .medium))
                        .foregroundStyle(mark).offset(x: size * 0.35, y: -size * 0.31)
                }
            }
            .rotationEffect(.degrees(reducedMotion ? 0 : hovered ? 5 : floating ? -3 : 1))
            .offset(y: reducedMotion ? 0 : floating ? -6 : 1)
            .scaleEffect(hovered ? 1.045 : 1)
        }
        .frame(width: size * 1.16, height: size * 1.16)
        .animation(reducedMotion ? nil : .easeInOut(duration: 2.3).repeatForever(autoreverses: true), value: floating)
        .animation(reducedMotion ? nil : DoppikoTheme.spring, value: hovered)
        .onAppear { floating = true }
        .onHover { hovered = $0 }
        .accessibilityHidden(true)
    }
}

struct WaveformView: View {
    var active = true
    var reducedMotion = false
    var color = DoppikoTheme.green
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !active || reducedMotion)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<19, id: \.self) { i in
                    let wave = abs(sin(time * 3.6 + Double(i) * 0.65) * cos(time * 1.4 + Double(i) * 0.3))
                    Capsule().fill(color.opacity(i < 3 || i > 15 ? 0.4 : 0.85))
                        .frame(width: 3, height: active ? 5 + wave * 22 : 5)
                }
            }.frame(height: 30)
        }.accessibilityLabel(active ? "Голосовая анимация" : "Ожидание")
    }
}
