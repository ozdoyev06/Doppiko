// Cursor geometry adapted from farzaa/clicky. MIT license in Resources/ThirdPartyNotices.txt.
import AppKit
import SwiftUI

@MainActor
struct QuickControlsView: View {
    @ObservedObject var model: AppModel
    let close: () -> Void
    let openConversation: () -> Void
    let showSettings: () -> Void
    let replayOnboarding: () -> Void
    let quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                DoppikoCursorMark(size: 18, reducedMotion: model.reducedMotion)
                Text("doppiko").font(DoppikoTheme.brand(15)).tracking(-0.3)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(status).font(DoppikoTheme.font(14, weight: .medium))
                HStack(spacing: 7) {
                    Text("⌃⌥").font(.system(size: 11, design: .monospaced))
                    Text(model.ui("Talk", "Говорить"))
                    Spacer()
                    Text("Esc").font(.system(size: 10, design: .monospaced))
                    Text(model.ui("Stop", "Стоп"))
                }.font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.secondary)
            }
            Button(action: openConversation) {
                HStack {
                    DoppikoSymbol(.chat, size: 13)
                    Text(model.ui("Chat", "Чат"))
                    Spacer()
                    Text("⌥ Space").font(.system(size: 10, design: .monospaced))
                }
            }.buttonStyle(DoppikoButtonStyle(primary: true))
            Toggle(isOn: $model.screenEnabled) {
                Label { Text(model.ui("Screen", "Экран")) } icon: { DoppikoSymbol(.screen, size: 13) }
            }.toggleStyle(.switch).controlSize(.small)
            Toggle(isOn: $model.computerEnabled) {
                Label { Text(model.ui("Control Mac", "Управлять Mac")) } icon: { DoppikoSymbol(.computer, size: 13) }
            }.toggleStyle(.switch).controlSize(.small)
            if model.isBusy {
                Button { model.stop() } label: {
                    Label { Text(model.ui("Stop", "Остановить")) } icon: { DoppikoSymbol(.stop, size: 10) }
                }.buttonStyle(DoppikoButtonStyle())
            }
            Divider().overlay(DoppikoTheme.line)
            HStack {
                Text(String(format: "≈ $%.3f", model.spentUSD)).font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.secondary)
                    .accessibilityLabel(model.ui("Estimated usage", "Примерный расход"))
                Spacer()
                Button(action: replayOnboarding) { DoppikoSymbol(.person, size: 14) }
                    .buttonStyle(.plain).help(model.ui("Setup", "Знакомство"))
                    .accessibilityLabel(model.ui("Setup", "Знакомство"))
                Button(action: showSettings) { DoppikoSymbol(.settings, size: 14) }
                    .buttonStyle(.plain).help(model.ui("Settings", "Настройки"))
                    .accessibilityLabel(model.ui("Settings", "Настройки"))
            }
        }.font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.ink)
            .padding(16).frame(width: 280).background(DoppikoTheme.paper)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .preferredColorScheme(.dark)
    }

    private var status: String {
        switch model.mode {
        case .idle: return model.ui("Ready", "Готов")
        case .listening: return model.ui("Listening", "Слушаю")
        case .thinking: return model.ui("Thinking", "Думаю")
        case .working: return model.ui("Working", "Выполняю")
        case .speaking: return model.ui("Speaking", "Отвечаю")
        }
    }
}

/// The original licensed equilateral cursor path, preserved at its native size.
struct ReferenceTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let size = min(rect.width, rect.height)
        let height = size * sqrt(3.0) / 2.0
        path.move(to: CGPoint(x: rect.midX, y: rect.midY - height / 1.5))
        path.addLine(to: CGPoint(x: rect.midX - size / 2, y: rect.midY + height / 3))
        path.addLine(to: CGPoint(x: rect.midX + size / 2, y: rect.midY + height / 3))
        path.closeSubpath()
        return path
    }
}

/// A transparent, non-key, click-through overlay. Mouse coordinates are the
/// only system input read; the white cursor stays legible on light desktops
/// through a neutral hairline, without a colored glow or heavy elevation.
@MainActor
struct FollowingCursorView: View {
    @ObservedObject var model: AppModel
    let screenFrame: CGRect
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @State private var cursorPosition: CGPoint
    @State private var mouseIsOnScreen: Bool

    init(model: AppModel, screenFrame: CGRect) {
        self.model = model
        self.screenFrame = screenFrame
        let mouse = NSEvent.mouseLocation
        _cursorPosition = State(initialValue: Self.position(for: mouse, in: screenFrame))
        _mouseIsOnScreen = State(initialValue: screenFrame.contains(mouse))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear

            // Pointer geometry and screen coordinates remain unchanged.
            ReferenceTriangle()
                .fill(DoppikoTheme.ink)
                .overlay(ReferenceTriangle().stroke(Color.black.opacity(0.65), lineWidth: 0.7))
                .frame(width: 16, height: 16)
                .rotationEffect(.degrees(-35))
                .opacity(showCursor ? 1 : 0)
                .position(cursorPosition)

            if isVisible && model.mode == .listening {
                ReferenceMicrophoneSignal(meter: model.microphoneMeter, reducedMotion: model.reducedMotion)
                    .position(cursorPosition)
            }

            if isVisible && isProcessing {
                ReferenceSpinnerView(reducedMotion: model.reducedMotion)
                    .position(cursorPosition)
            }

            if isVisible && (model.mode == .speaking || model.mode == .listening) {
                Text(bubbleText)
                    .font(DoppikoTheme.font(12))
                    .foregroundStyle(DoppikoTheme.ink)
                    .lineSpacing(3)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: bubbleWidth, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(DimensionGlass(radius: 16))
                    .position(bubblePosition)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .preferredColorScheme(.dark)
        .animation(motionDisabled ? nil : .easeOut(duration: 0.08), value: cursorPosition)
        .animation(motionDisabled ? nil : .easeInOut(duration: 0.18), value: model.mode)
        .animation(motionDisabled ? nil : .easeOut(duration: 0.2), value: isVisible)
        .task(id: trackingActive) { @MainActor in
            guard trackingActive else {
                mouseIsOnScreen = false
                return
            }
            while !Task.isCancelled {
                let mouse = NSEvent.mouseLocation
                mouseIsOnScreen = screenFrame.contains(mouse)
                if mouseIsOnScreen {
                    let point = Self.position(for: mouse, in: screenFrame)
                    if point != cursorPosition { cursorPosition = point }
                }
                do { try await Task.sleep(for: .milliseconds(33)) }
                catch { break }
            }
        }
    }

    private var isVisible: Bool { model.buddyVisible && mouseIsOnScreen && model.mode != .idle }
    private var trackingActive: Bool { model.buddyVisible && model.mode != .idle }
    private var motionDisabled: Bool { model.reducedMotion || systemReducedMotion }
    private var showCursor: Bool { isVisible && (model.mode == .idle || model.mode == .speaking) }
    private var isProcessing: Bool { model.mode == .thinking || model.mode == .working }
    private var bubbleWidth: CGFloat { model.mode == .listening ? 108 : min(230, max(140, screenFrame.width - 60)) }

    private var bubbleText: String {
        if model.mode == .listening { return model.ui("Listening…", "Слушаю…") }
        let answer = model.messages.last(where: { $0.role == .assistant })?.text ?? model.ui("Ready.", "Готов помочь.")
        let compact = answer.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return compact.count > 80 ? String(compact.prefix(80)) + "…" : compact
    }

    private var bubblePosition: CGPoint {
        let halfWidth = (bubbleWidth + 24) / 2
        let rightX = cursorPosition.x + 16 + halfWidth
        let x = rightX + halfWidth <= screenFrame.width - 12
            ? rightX : max(halfWidth + 12, cursorPosition.x - 16 - halfWidth)
        return CGPoint(x: x, y: min(screenFrame.height - 50, max(44, cursorPosition.y + 20)))
    }

    private static func position(for mouse: CGPoint, in frame: CGRect) -> CGPoint {
        let localX = mouse.x - frame.origin.x + 35
        let localY = frame.height - (mouse.y - frame.origin.y) + 25
        return CGPoint(x: min(max(localX, 14), frame.width - 14), y: min(max(localY, 14), frame.height - 14))
    }
}

private struct ReferenceMicrophoneSignal: View {
    @ObservedObject var meter: VoiceCapture
    let reducedMotion: Bool

    var body: some View {
        DoppikoCursorMark(size: 18, active: true, reducedMotion: reducedMotion,
                          level: meter.isRecording ? meter.level : 0)
            .padding(5)
            .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

private struct ReferenceSpinnerView: View {
    let reducedMotion: Bool
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion

    var body: some View {
        Group {
            if reducedMotion || systemReducedMotion {
                DoppikoSymbol(.computer, size: 14)
            } else {
                ProgressView().controlSize(.small).tint(DoppikoTheme.ink)
            }
        }
        .frame(width: 16, height: 16).padding(5)
        .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
