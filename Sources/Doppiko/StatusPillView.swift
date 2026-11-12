import SwiftUI

/// The capsule only describes actual app states. Motion comes from its reveal
/// and a small droplet change, never from an invented microphone waveform.
struct StatusPillView: View {
    @ObservedObject var model: AppModel
    var stop: () -> Void
    var openConversation: () -> Void
    var body: some View {
        DoppikoStatusCapsule(mode: model.mode, microphoneReady: model.microphoneReady,
                             reducedMotion: model.reducedMotion, meter: model.microphoneMeter,
                             stop: stop, openConversation: openConversation)
    }
}

/// Stateless presentation inputs also allow offline native rendering of each
/// capsule state without opening a microphone or creating an API request.
struct DoppikoStatusCapsule: View {
    var mode: CompanionMode
    var microphoneReady: Bool
    var reducedMotion: Bool
    var meter: VoiceCapture? = nil
    var stop: () -> Void
    var openConversation: () -> Void
    @State private var hovering = false
    private var isBusy: Bool { mode != .idle }

    private var label: String {
        switch mode {
        case .idle: return "doppiko"
        case .listening: return microphoneReady ? "Слушаю" : "Микрофон…"
        case .thinking: return "Думаю"
        case .speaking: return "Отвечаю"
        case .working: return "Выполняю"
        }
    }

    var body: some View {
        HStack(spacing: isBusy ? 11 : 8) {
            Button(action: openConversation) {
                HStack(spacing: isBusy ? 11 : 8) {
                    capsuleMark
                    Text(label)
                        .font(isBusy ? DoppikoTheme.font(13, weight: .medium) : DoppikoTheme.brand(13))
                        .tracking(-0.15).lineLimit(1)
                        .contentTransition(.opacity)
                    if isBusy { Spacer(minLength: 0) }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain).accessibilityLabel("Открыть Doppiko. \(label)")
            if isBusy {
                Button(action: stop) {
                    Image(systemName: "stop.fill").font(.system(size: 9, weight: .medium))
                        .frame(width: 27, height: 27)
                        .background(Color.white.opacity(0.075), in: Circle())
                }.buttonStyle(.plain).accessibilityLabel("Остановить Doppiko")
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .padding(.horizontal, isBusy ? 15 : 13)
        .frame(width: isBusy ? 232 : 116, height: isBusy ? 44 : 36)
        .foregroundStyle(DoppikoTheme.ink)
        .background(Color(white: hovering ? 0.105 : 0.065), in: Capsule())
        .shadow(color: .black.opacity(0.25), radius: 9, y: 3)
        .onHover { hovering = $0 }
        .animation(reducedMotion ? nil : DoppikoTheme.spring, value: mode)
        .animation(reducedMotion ? nil : .easeOut(duration: 0.16), value: hovering)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var capsuleMark: some View {
        if mode == .listening, microphoneReady, !reducedMotion, let meter {
            MicrophoneDropMark(meter: meter)
        } else {
            DoppikoDropMark(size: isBusy ? 23 : 18, active: isBusy, reducedMotion: reducedMotion)
        }
    }
}

/// Keep meter observation inside the small mark. Audio-level updates do not
/// invalidate the chat transcript, settings, or the rest of the status capsule.
private struct MicrophoneDropMark: View {
    @ObservedObject var meter: VoiceCapture

    var body: some View {
        DoppikoDropMark(size: 23, active: true, level: meter.isRecording ? meter.level : 0)
    }
}
