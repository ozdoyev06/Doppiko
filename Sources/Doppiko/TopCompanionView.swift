import SwiftUI

enum CompanionInteractionPolicy {
    static func allowsInteraction(visibility: CGFloat, requiresReadableConsent: Bool) -> Bool {
        visibility.isFinite && visibility >= (requiresReadableConsent ? 0.85 : 0.03)
    }
}

struct CompanionMotionSample: Equatable {
    var reveal: CGFloat = 0
    var activity: CGFloat = 0
}

/// Updated only during a bounded native reveal. The surface and opacity
/// wrappers observe it; the chat hierarchy does not subscribe to frame ticks.
@MainActor final class CompanionMotionState: ObservableObject {
    @Published var sample = CompanionMotionSample()
}

/// The window is positioned by AppDelegate. A single lightweight surface
/// morphs from the compact black island into the card; chat keeps a stable layout
/// while the native window reveals it, avoiding a transcript reflow per frame.
struct TopCompanionView: View {
    @ObservedObject var model: AppModel
    var expanded: Bool
    var focusInput = false
    var close: () -> Void // Kept for call-site compatibility; there is no close control.
    var showMain: () -> Void
    var open: () -> Void
    var contentSize = CompanionGeometry.preferredContentSize
    var menuBarHeight: CGFloat = 24
    var motion: CompanionMotionState
    var keepsContentMounted = false
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @State private var hovering = false
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var reducedMotion: Bool { model.reducedMotion || systemReducedMotion }
    private var durationScale: Double {
        let scale = model.motionDurationScale
        return scale.isFinite ? min(2, max(0.25, scale)) : 1
    }
    private var presentedMode: CompanionMode {
        if model.isPreviewingVoice && (model.showingOnboarding || model.page == .settings) { return .idle }
        return model.speechIsPlaying ? .speaking : model.mode
    }
    private var showsActivity: Bool { presentedMode != .idle || model.pendingApproval != nil }
    private var status: String {
        if model.pendingApproval != nil { return model.ui("Confirm", "Подтвердить") }
        switch presentedMode {
        case .idle: return "Doppiko"
        case .listening: return model.microphoneReady ? model.ui("Listening", "Слушаю") : model.ui("Microphone…", "Микрофон…")
        case .thinking: return model.ui("Thinking", "Думаю")
        case .speaking: return model.ui("Speaking", "Отвечаю")
        case .working: return model.ui("Working", "Выполняю")
        }
    }
    private var hasConversation: Bool { model.messages.contains { $0.role == .user } }
    private var cardSize: CGSize {
        CGSize(width: max(1, min(CompanionGeometry.preferredContentSize.width, contentSize.width)),
               height: max(1, min(CompanionGeometry.preferredContentSize.height, contentSize.height)))
    }
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                CompanionLiquidLayer(motion: motion, hovering: hovering, anchorHeight: menuBarHeight)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .allowsHitTesting(false)
                if expanded || keepsContentMounted {
                    CompanionCardReveal(motion: motion, anchorHeight: menuBarHeight,
                                        requiresReadableConsent: model.pendingApproval != nil) {
                        miniChat.frame(width: cardSize.width, height: cardSize.height, alignment: .top)
                    }
                    .allowsHitTesting(expanded)
                }
                if !expanded {
                    CompanionCompactReveal(motion: motion) {
                        if showsActivity { busyBar } else { idleBar }
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
            .clipped()
        }
        .foregroundStyle(DoppikoTheme.ink)
        .preferredColorScheme(.dark).tint(DoppikoTheme.ink)
        .environment(\.doppikoMotionScale, reducedMotion ? 0 : model.motionDurationScale)
        .environment(\.doppikoDepthEnabled, model.profile.motion.showDepth && !lowPowerMode)
        .doppikoNeutralControls()
        .animation(reducedMotion ? nil : .easeInOut(duration: 0.18 * durationScale), value: presentedMode)
        .animation(reducedMotion ? nil : .easeOut(duration: 0.16 * durationScale), value: hovering)
        .onChange(of: expanded) { _, open in if open { hovering = false } }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private var idleBar: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                DoppikoCursorMark(size: 9, reducedMotion: true).opacity(0.86)
                Text("Doppiko").font(DoppikoTheme.font(9.5, weight: .medium)).tracking(-0.1)
                    .foregroundStyle(Color.white.opacity(hovering ? 0.94 : 0.76))
            }
            .frame(width: 104, height: min(18, max(10, menuBarHeight - 6)))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.ui("Open Doppiko", "Открыть Doppiko"))
        .onHover { hovering = $0 }
    }

    private var busyBar: some View {
        HStack(spacing: 9) {
            Button(action: open) {
                HStack(spacing: 10) {
                    activityMark
                    Text(status).font(DoppikoTheme.font(12, weight: .medium)).lineLimit(1)
                        .contentTransition(.opacity)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.ui("Open Doppiko. ", "Открыть Doppiko. ") + status)
            Button { model.stop() } label: {
                Image(systemName: "stop.fill").font(.system(size: 8, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.ui("Stop", "Остановить"))
        }
        .padding(.horizontal, 12)
        .frame(width: 208, height: 36)
        .frame(width: 224, height: 44, alignment: .center)
    }

    @ViewBuilder private var activityMark: some View {
        if model.speechIsPlaying {
            Image(systemName: "speaker.wave.2.fill").font(.system(size: 13, weight: .medium))
                .frame(width: 19, height: 19).accessibilityHidden(true)
        } else if presentedMode == .listening && model.microphoneReady && !reducedMotion {
            TopMicrophoneMark(meter: model.microphoneMeter, durationScale: durationScale)
        } else {
            CompanionActivityMark(mode: presentedMode, reducedMotion: reducedMotion || lowPowerMode, durationScale: durationScale)
        }
    }

    private var miniChat: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                DoppikoCursorMark(size: 16, reducedMotion: reducedMotion)
                Text("Doppiko").font(DoppikoTheme.font(13, weight: .medium)).tracking(-0.25)
                if showsActivity {
                    if model.speechIsPlaying {
                        Image(systemName: "speaker.wave.2").font(.system(size: 10, weight: .medium))
                            .foregroundStyle(DoppikoTheme.muted).accessibilityHidden(true)
                    }
                    Text(status).font(DoppikoTheme.font(10.5)).foregroundStyle(DoppikoTheme.muted).lineLimit(1)
                }
                Spacer(minLength: 12)
                IconButton(symbol: "arrow.up.left.and.arrow.down.right", label: model.ui("Open main window", "Открыть главное окно"), size: 28) {
                    model.page = .home; showMain()
                }
                IconButton(symbol: "gearshape", label: model.ui("Settings", "Настройки"), size: 28) { openSettings() }
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 5)
            if hasConversation {
                ChatTranscript(model: model) { openSettings() }
            } else {
                compactEmptyState
            }
            ChatComposer(model: model, compact: true, autofocus: focusInput)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
    }

    private var compactEmptyState: some View {
        VStack(spacing: 11) {
            Spacer(minLength: 8)
            if showsActivity {
                HStack(spacing: 8) {
                    activityMark
                    Text(status).font(DoppikoTheme.font(19, weight: .medium)).tracking(-0.45)
                }
            } else {
                Text(model.ui("What’s next?", "Что сделаем?")).font(DoppikoTheme.font(21, weight: .medium)).tracking(-0.55)
                Text(model.ui("Hold ", "Удерживайте ") + model.activationChord.displayName + model.ui(" to talk", " для записи"))
                    .font(DoppikoTheme.font(11))
                    .foregroundStyle(DoppikoTheme.muted)
                if !model.isKeyConfigured {
                    Button(model.ui("Connect OpenAI", "Подключить OpenAI")) { openSettings() }
                        .buttonStyle(DoppikoButtonStyle(primary: true))
                } else if !model.permissionsReady {
                    Button(model.ui("Mac access", "Доступ к Mac")) { openSettings() }
                        .buttonStyle(DoppikoButtonStyle(primary: true))
                }
            }
            Spacer(minLength: 8)
            if model.lastError != nil || model.pendingApproval != nil || !model.transcriptPreview.isEmpty {
                LiveTaskStatus(model: model)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openSettings() {
        model.page = .settings
        showMain()
    }
}

/// Only this small mark observes the real microphone meter. The rest of the
/// card is unaffected by its 20 Hz updates. There is no simulated waveform.
private struct TopMicrophoneMark: View {
    @ObservedObject var meter: VoiceCapture
    var durationScale: Double
    var body: some View {
        DoppikoCursorMark(size: 17, active: true, level: meter.level)
            .animation(.easeOut(duration: 0.1 * durationScale), value: meter.level)
    }
}

/// The only timeline lives in a tiny busy-state glyph. Idle and reduced-motion
/// presentations never mount it; thinking does not redraw the chat transcript.
private struct CompanionActivityMark: View {
    let mode: CompanionMode
    let reducedMotion: Bool
    let durationScale: Double

    var body: some View {
        Group {
            if reducedMotion || mode == .idle {
                DoppikoCursorMark(size: 17, reducedMotion: true)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
                    let phase = timeline.date.timeIntervalSinceReferenceDate * 3.2 / durationScale
                    if mode == .thinking || mode == .listening {
                        Canvas { context, size in
                            for index in 0..<3 {
                                let signal = (sin(phase - Double(index) * 0.9) + 1) / 2
                                let centre = CGPoint(x: 3.5 + CGFloat(index) * 5.5,
                                                     y: size.height / 2 - CGFloat(signal) * 1.6)
                                let rect = CGRect(x: centre.x - 1.6, y: centre.y - 1.6, width: 3.2, height: 3.2)
                                context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(0.32 + signal * 0.64)))
                            }
                        }
                    } else if mode == .working {
                        DoppikoCursorMark(size: 17, reducedMotion: true)
                            .offset(x: sin(phase * 0.7) * 1.3, y: cos(phase * 0.7) * 0.8)
                    } else {
                        DoppikoCursorMark(size: 17, reducedMotion: true)
                            .scaleEffect(0.98 + (sin(phase) + 1) * 0.035)
                            .opacity(0.82 + (sin(phase) + 1) * 0.09)
                    }
                }
            }
        }
        .frame(width: 19, height: 19)
        .accessibilityHidden(true)
    }
}

private struct CompanionLiquidLayer: View {
    @ObservedObject var motion: CompanionMotionState
    var hovering: Bool
    var anchorHeight: CGFloat

    var body: some View {
        let p = Double(motion.sample.reveal), a = Double(motion.sample.activity)
        let idleTop = hovering ? 0.055 : 0.035, idleBottom = hovering ? 0.035 : 0.02
        let compactTop = idleTop + (0.045 - idleTop) * a
        let compactBottom = idleBottom + (0.02 - idleBottom) * a
        CompanionLiquidSurface(expansion: motion.sample.reveal, activity: motion.sample.activity,
                               hover: hovering ? 1 : 0, anchorHeight: anchorHeight)
            .fill(LinearGradient(colors: [Color(white: compactTop + (0.065 - compactTop) * p),
                                          Color(white: compactBottom + (0.035 - compactBottom) * p)],
                                 startPoint: .top, endPoint: .bottom))
    }
}

private struct CompanionCardReveal<Content: View>: View {
    @ObservedObject var motion: CompanionMotionState
    let anchorHeight: CGFloat
    let requiresReadableConsent: Bool
    let content: Content
    init(motion: CompanionMotionState, anchorHeight: CGFloat, requiresReadableConsent: Bool,
         @ViewBuilder content: () -> Content) {
        self.motion = motion; self.anchorHeight = anchorHeight
        self.requiresReadableConsent = requiresReadableConsent; self.content = content()
    }
    var body: some View {
        let visibility = CompanionGeometry.liquidEase((motion.sample.reveal - 0.70) / 0.28)
        let interactive = CompanionInteractionPolicy.allowsInteraction(visibility: visibility,
                                                                        requiresReadableConsent: requiresReadableConsent)
        content
            .opacity(Double(visibility))
            .offset(y: (1 - visibility) * 5)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .mask(CompanionLiquidSurface(expansion: motion.sample.reveal, activity: motion.sample.activity,
                                         hover: 0, anchorHeight: anchorHeight))
            .allowsHitTesting(interactive)
            .accessibilityHidden(!interactive)
    }
}

private struct CompanionCompactReveal<Content: View>: View {
    @ObservedObject var motion: CompanionMotionState
    let content: Content
    init(motion: CompanionMotionState, @ViewBuilder content: () -> Content) {
        self.motion = motion; self.content = content()
    }
    var body: some View {
        content
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .opacity(Double(1 - CompanionGeometry.liquidEase(motion.sample.reveal / 0.14)))
    }
}

/// The capsule releases into a narrow neck and a rounded belly before its
/// shoulders widen into the final panel. All stages use one closed path.
private struct CompanionLiquidSurface: Shape {
    var expansion: CGFloat
    var activity: CGFloat
    var hover: CGFloat
    var anchorHeight: CGFloat
    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(expansion, AnimatablePair(activity, hover)) }
        set { expansion = newValue.first; activity = newValue.second.first; hover = newValue.second.second }
    }

    func path(in rect: CGRect) -> Path {
        let m = CompanionGeometry.liquidMetrics(in: rect, reveal: expansion, activity: activity,
                                                 hover: hover, anchorHeight: anchorHeight)
        let b = m.bounds, x = b.midX, c = m.corner, k: CGFloat = 0.55228475
        let capR = x + m.capHalfWidth, capL = x - m.capHalfWidth
        let neckR = x + m.neckHalfWidth, neckL = x - m.neckHalfWidth
        let neckHeight = m.neckY - b.minY, shoulderHeight = m.bellyY - m.neckY
        var path = Path()
        path.move(to: CGPoint(x: capL, y: b.minY))
        path.addLine(to: CGPoint(x: capR, y: b.minY))
        path.addCurve(to: CGPoint(x: neckR, y: m.neckY),
                      control1: CGPoint(x: capR + (neckR - capR) * k, y: b.minY),
                      control2: CGPoint(x: neckR, y: m.neckY - neckHeight * k))
        path.addCurve(to: CGPoint(x: b.maxX, y: m.bellyY),
                      control1: CGPoint(x: neckR, y: m.neckY + shoulderHeight * 0.45),
                      control2: CGPoint(x: b.maxX, y: m.bellyY - shoulderHeight * 0.45))
        path.addLine(to: CGPoint(x: b.maxX, y: b.maxY - c))
        path.addCurve(to: CGPoint(x: b.maxX - c, y: b.maxY),
                      control1: CGPoint(x: b.maxX, y: b.maxY - c + c * k),
                      control2: CGPoint(x: b.maxX - c + c * k, y: b.maxY))
        path.addLine(to: CGPoint(x: b.minX + c, y: b.maxY))
        path.addCurve(to: CGPoint(x: b.minX, y: b.maxY - c),
                      control1: CGPoint(x: b.minX + c - c * k, y: b.maxY),
                      control2: CGPoint(x: b.minX, y: b.maxY - c + c * k))
        path.addLine(to: CGPoint(x: b.minX, y: m.bellyY))
        path.addCurve(to: CGPoint(x: neckL, y: m.neckY),
                      control1: CGPoint(x: b.minX, y: m.bellyY - shoulderHeight * 0.45),
                      control2: CGPoint(x: neckL, y: m.neckY + shoulderHeight * 0.45))
        path.addCurve(to: CGPoint(x: capL, y: b.minY),
                      control1: CGPoint(x: neckL, y: m.neckY - neckHeight * k),
                      control2: CGPoint(x: capL - (capL - neckL) * k, y: b.minY))
        path.closeSubpath()
        return path
    }
}
