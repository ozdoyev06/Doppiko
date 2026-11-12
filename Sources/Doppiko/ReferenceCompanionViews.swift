// Cursor geometry adapted from farzaa/clicky. MIT license in Resources/ThirdPartyNotices.txt.
import AppKit
import Combine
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
                Text("doppiko").font(DoppikoTheme.brand(15)).tracking(-0.3)
                Spacer()
                IconButton(symbol: "xmark", label: "Закрыть", size: 24) { close() }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(model.statusText).font(DoppikoTheme.font(14, weight: .medium))
                Text("Control + Option — удерживать для записи.").font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.secondary)
                Text("Escape — остановить всё.").font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.secondary)
            }
            Button(action: openConversation) {
                HStack { Text("Открыть разговор"); Spacer(); Text("⌥ Space").font(.system(size: 10, design: .monospaced)) }
            }.buttonStyle(DoppikoButtonStyle(primary: true))
            Toggle("Контекст экрана", isOn: $model.screenEnabled).toggleStyle(.switch).controlSize(.small)
            Toggle("Управление Mac", isOn: $model.computerEnabled).toggleStyle(.switch).controlSize(.small)
            if model.isBusy {
                Button("Остановить") { model.stop() }.buttonStyle(DoppikoButtonStyle())
            }
            Divider().overlay(DoppikoTheme.line)
            HStack {
                Text(String(format: "Расход ≈ $%.3f", model.spentUSD)).font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.secondary)
                Spacer()
                Button(action: showSettings) { Image(systemName: "slider.horizontal.3") }.buttonStyle(.plain).help("Настройки")
                Button(action: quit) { Image(systemName: "power") }.buttonStyle(.plain).help("Завершить Doppiko")
            }
        }.font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.ink)
            .padding(16).frame(width: 280).background(DoppikoTheme.paper)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .preferredColorScheme(.dark)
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
    @State private var cursorPosition: CGPoint
    @State private var mouseIsOnScreen: Bool
    private let trackingTimer = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()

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

            // Keep all three states mounted and cross-fade them in place.
            ReferenceTriangle()
                .fill(DoppikoTheme.ink)
                .overlay(ReferenceTriangle().stroke(Color.black.opacity(0.65), lineWidth: 0.7))
                .frame(width: 16, height: 16)
                .rotationEffect(.degrees(-35))
                .opacity(showCursor ? 1 : 0)
                .position(cursorPosition)

            ReferenceWaveformView(active: model.mode == .listening, reducedMotion: model.reducedMotion)
                .opacity(isVisible && model.mode == .listening ? 1 : 0)
                .position(cursorPosition)

            ReferenceSpinnerView(active: isProcessing, reducedMotion: model.reducedMotion)
                .opacity(isVisible && isProcessing ? 1 : 0)
                .position(cursorPosition)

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
        .animation(model.reducedMotion ? nil : .easeOut(duration: 0.08), value: cursorPosition)
        .animation(model.reducedMotion ? nil : .easeInOut(duration: 0.18), value: model.mode)
        .animation(model.reducedMotion ? nil : .easeOut(duration: 0.2), value: isVisible)
        .onReceive(trackingTimer) { _ in
            guard model.buddyVisible && model.mode != .idle else {
                mouseIsOnScreen = false
                return
            }
            let mouse = NSEvent.mouseLocation
            mouseIsOnScreen = screenFrame.contains(mouse)
            if mouseIsOnScreen {
                let point = Self.position(for: mouse, in: screenFrame)
                if point != cursorPosition { cursorPosition = point }
            }
        }
    }

    private var isVisible: Bool { model.buddyVisible && mouseIsOnScreen && model.mode != .idle }
    private var showCursor: Bool { isVisible && (model.mode == .idle || model.mode == .speaking) }
    private var isProcessing: Bool { model.mode == .thinking || model.mode == .working }
    private var bubbleWidth: CGFloat { model.mode == .listening ? 108 : min(230, max(140, screenFrame.width - 60)) }

    private var bubbleText: String {
        if model.mode == .listening { return "Слушаю…" }
        let answer = model.messages.last(where: { $0.role == .assistant })?.text ?? "Готов помочь."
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

private struct ReferenceWaveformView: View {
    let active: Bool
    let reducedMotion: Bool
    private let profile: [CGFloat] = [0.4, 0.7, 1, 0.7, 0.4]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active || reducedMotion)) { context in
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<5, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(DoppikoTheme.ink)
                        .frame(width: 2, height: height(index, time: context.date.timeIntervalSinceReferenceDate))
                }
            }
            .padding(5)
            .background(DimensionGlass(radius: 10))
        }
    }

    private func height(_ index: Int, time: Double) -> CGFloat {
        guard !reducedMotion else { return 3 + 7 * profile[index] }
        let phase = time * 7 + Double(index) * 0.7
        return 3 + (CGFloat(sin(phase) + 1) / 2 * 10 * profile[index])
    }
}

private struct ReferenceSpinnerView: View {
    let active: Bool
    let reducedMotion: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active || reducedMotion)) { context in
            Circle()
                .trim(from: 0.15, to: 0.85)
                .stroke(DoppikoTheme.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: 14, height: 14)
                .rotationEffect(.degrees(reducedMotion ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8 * 360))
                .padding(5)
                .background(DimensionGlass(radius: 10))
        }
    }
}
