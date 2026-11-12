import SwiftUI

/// A quiet menu-bar anchor. Hover and native window expansion are coordinated
/// by AppDelegate; this view owns only the visible bar and real chat contents.
struct TopCompanionView: View {
    @ObservedObject var model: AppModel
    var expanded: Bool
    var focusInput = false
    var close: () -> Void
    var showMain: () -> Void
    var open: () -> Void

    private var status: String {
        switch model.mode {
        case .idle: return "Doppiko"
        case .listening: return model.microphoneReady ? "Слушаю" : "Микрофон…"
        case .thinking: return "Думаю"
        case .speaking: return "Отвечаю"
        case .working: return "Выполняю"
        }
    }

    private var hasConversation: Bool { model.messages.contains { $0.role == .user } }

    var body: some View {
        Group {
            if expanded {
                miniChat.transition(.opacity)
            } else if model.isBusy {
                busyBar.transition(.opacity)
            } else {
                idleBar.transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: expanded ? 26 : model.isBusy ? 8 : 4, style: .continuous)
                .fill(Color.black)
                .padding(.horizontal, expanded ? 0 : model.isBusy ? 8 : 10)
                .padding(.vertical, expanded ? 0 : model.isBusy ? 4 : 8)
        }
        .clipped()
        .foregroundStyle(DoppikoTheme.ink)
        .preferredColorScheme(.dark).tint(DoppikoTheme.ink)
        .animation(model.reducedMotion ? nil : .easeOut(duration: 0.15), value: expanded)
        .animation(model.reducedMotion ? nil : .easeOut(duration: 0.15), value: model.isBusy)
    }

    private var idleBar: some View {
        Button(action: open) {
            Color.clear
                .frame(width: 124, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Открыть Doppiko")
    }

    private var busyBar: some View {
        HStack(spacing: 9) {
            Button(action: open) {
                HStack(spacing: 9) {
                    if model.mode == .listening && model.microphoneReady && !model.reducedMotion {
                        TopMicrophoneMark(meter: model.microphoneMeter)
                    } else {
                        DoppikoDropMark(size: 16, active: true, reducedMotion: model.reducedMotion)
                    }
                    Text(status).font(DoppikoTheme.font(12, weight: .medium)).lineLimit(1)
                        .contentTransition(.opacity)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Открыть Doppiko. \(status)")
            Button { model.stop() } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 8, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.075), in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("Остановить Doppiko")
        }
        .padding(.horizontal, 12)
        .frame(width: 208, height: 36)
        .frame(width: 224, height: 44, alignment: .center)
    }

    private var miniChat: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Doppiko").font(DoppikoTheme.font(13, weight: .medium)).tracking(-0.2)
                Spacer(minLength: 12)
                IconButton(symbol: "slider.horizontal.3", label: "Настройки", size: 27) { openSettings() }
                IconButton(symbol: "xmark", label: "Свернуть", size: 27) { close() }
            }
            .padding(.horizontal, 19).padding(.top, 12).padding(.bottom, 4)

            if hasConversation {
                ChatTranscript(model: model) { openSettings() }
            } else {
                compactEmptyState
            }
            ChatComposer(model: model, compact: true, autofocus: focusInput)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    /// The initial compact window has less height than the full conversation
    /// panel. Keep its empty state small while reusing the working status,
    /// transcript and composer rather than a separate demo conversation.
    private var compactEmptyState: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                Text(model.isBusy ? model.statusText : "Чем помочь?")
                    .font(DoppikoTheme.font(21, weight: .medium)).tracking(-0.5)
                Text(model.mode == .listening ? "Отпустите ⌃⌥, когда закончите." : "Напишите или удерживайте ⌃⌥ и говорите.")
                    .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.isBusy {
                    if !model.isKeyConfigured {
                        Button("Подключить OpenAI") { openSettings() }.buttonStyle(DoppikoButtonStyle())
                            .padding(.top, 4)
                    } else if !model.permissionsReady {
                        Button("Настроить доступ к Mac") { openSettings() }.buttonStyle(DoppikoButtonStyle())
                            .padding(.top, 4)
                    }
                }
                LiveTaskStatus(model: model)
            }
            .padding(.horizontal, 25).padding(.top, 15).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openSettings() {
        model.page = .settings
        showMain()
    }
}

/// Only this small mark observes the microphone's actual meter updates.
private struct TopMicrophoneMark: View {
    @ObservedObject var meter: VoiceCapture
    var body: some View {
        DoppikoDropMark(size: 16, active: true, level: meter.isRecording ? meter.level : 0)
    }
}
