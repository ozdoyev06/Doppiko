import AppKit
import SwiftUI

struct ConversationView: View {
    @ObservedObject var model: AppModel
    var close: () -> Void
    var showMain: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("doppiko").font(DoppikoTheme.brand(15)).tracking(-0.3)
                WindowDragArea().frame(maxWidth: .infinity).frame(height: 26)
                IconButton(symbol: "plus", label: "Новый разговор", size: 25) { model.newConversation() }
                IconButton(symbol: "gearshape", label: "Настройки", size: 25) { model.page = .settings; showMain() }
                IconButton(symbol: "xmark", label: "Скрыть окно", size: 25) { close() }
            }.padding(.horizontal, 18).padding(.top, 15).padding(.bottom, 12)
            Divider().overlay(DoppikoTheme.line)
            ChatTranscript(model: model) { model.page = .settings; showMain() }
            ChatComposer(model: model, compact: true)
        }
        .foregroundStyle(DoppikoTheme.ink).background(DoppikoTheme.paper)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(6).preferredColorScheme(.dark)
    }
}

struct ChatTranscript: View {
    @ObservedObject var model: AppModel
    var showCooldown = true
    var openSettings: () -> Void
    private var visibleMessages: [ChatMessage] {
        Array(model.messages.drop(while: { $0.role != .user }))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 23) {
                    if visibleMessages.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Удерживайте ⌃⌥ и говорите.")
                                .font(DoppikoTheme.font(14)).foregroundStyle(DoppikoTheme.secondary)
                            if !model.isKeyConfigured {
                                Button("Добавить ключ OpenAI") { openSettings() }
                                    .buttonStyle(.plain).font(DoppikoTheme.font(12))
                            } else if !model.permissionsReady {
                                Button("Настроить доступ к Mac") { openSettings() }
                                    .buttonStyle(.plain).font(DoppikoTheme.font(12))
                            }
                        }.padding(.top, 10)
                    } else {
                        ForEach(visibleMessages) { message in MessageBubble(message: message) }
                    }
                    LiveTaskStatus(model: model, showCooldown: showCooldown)
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(.horizontal, 24).padding(.vertical, 20)
            }
            .scrollIndicators(.hidden)
            .onChange(of: model.messages.count) { _, _ in scrollToBottom(proxy) }
            .onChange(of: model.taskDetail) { _, _ in scrollToBottom(proxy) }
            .onChange(of: model.transcriptPreview) { _, _ in scrollToBottom(proxy) }
            .onChange(of: model.pendingApproval) { _, _ in scrollToBottom(proxy) }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(model.reducedMotion ? nil : .easeOut(duration: 0.14)) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

struct ChatComposer: View {
    @ObservedObject var model: AppModel
    var compact = false
    @FocusState private var inputFocused: Bool
    private var stopAction: Bool { model.isBusy && !model.canSend }

    var body: some View {
        VStack(spacing: 9) {
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    if model.mode == .listening { model.finishListening() }
                    else { model.startListening(autoFinish: false) }
                } label: {
                    Image(systemName: model.mode == .listening ? "stop.fill" : "mic")
                        .font(.system(size: 15)).frame(width: 30, height: 32)
                }.buttonStyle(.plain).help("Начать или закончить запись")
                TextField("Сообщение…", text: $model.draft, axis: .vertical)
                    .font(DoppikoTheme.font(13)).textFieldStyle(.plain).lineLimit(1...4)
                    .padding(.vertical, 7).focused($inputFocused)
                    .onSubmit { if model.canSend { model.send() } }
                Button { stopAction ? model.stop() : model.send() } label: {
                    Image(systemName: stopAction ? "stop.fill" : "arrow.up")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.black)
                        .frame(width: 30, height: 30).background(.white, in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).disabled(!model.isBusy && !model.canSend)
                    .opacity(model.isBusy || model.canSend ? 1 : 0.3)
                    .accessibilityLabel(stopAction ? "Остановить" : "Отправить")
            }.padding(9).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(compact ? "⌃⌥ — голос" : "⌃⌥ — голос  ·  ⌥Пробел — окно")
                Spacer()
                Text("Esc — стоп")
            }.font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
        }
        .padding(.horizontal, compact ? 18 : 24).padding(.top, 7).padding(.bottom, compact ? 16 : 20)
        .onAppear { inputFocused = true }
        .onChange(of: model.isConversationVisible) { _, visible in if visible { inputFocused = true } }
    }
}

struct MessageBubble: View {
    let message: ChatMessage
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(message.role == .user ? "Вы" : "Doppiko")
                .font(DoppikoTheme.font(11, weight: .medium)).foregroundStyle(DoppikoTheme.smoke)
            Text(message.text).font(DoppikoTheme.font(14)).foregroundStyle(DoppikoTheme.ink)
                .lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragArea() }
    func updateNSView(_ nsView: NSView, context: Context) { }
    private class DragArea: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
}
