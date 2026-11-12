import AppKit
import SwiftUI

struct ConversationView: View {
    @ObservedObject var model: AppModel
    var close: () -> Void
    var showMain: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                DoppikoCursorMark(size: 18, active: model.isBusy, reducedMotion: model.reducedMotion)
                Text("doppiko").font(DoppikoTheme.brand(15)).tracking(-0.4)
                WindowDragArea().frame(maxWidth: .infinity).frame(height: 28)
                IconButton(symbol: DoppikoIcon.compose.systemName, label: model.ui("New chat", "Новый чат"), size: 28) { model.newConversation() }
                IconButton(symbol: DoppikoIcon.settings.systemName, label: model.ui("Settings", "Настройки"), size: 28) { model.page = .settings; showMain() }
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)
            ChatTranscript(model: model) { model.page = .settings; showMain() }
            ChatComposer(model: model, compact: true)
        }
        .foregroundStyle(DoppikoTheme.ink)
        .background(Color(hex: 0x111111), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
        .padding(8).preferredColorScheme(.dark).tint(DoppikoTheme.ink)
        .environment(\.doppikoMotionScale, model.motionDurationScale)
    }
}

@MainActor
struct ChatTranscript: View {
    @ObservedObject var model: AppModel
    var showCooldown = true
    var openSettings: () -> Void
    @StateObject private var scrollState = TranscriptScrollState()
    private var visibleMessages: [ChatMessage] {
        Array(model.messages.drop(while: { $0.role != .user }))
    }
    private var showsTaskStatus: Bool {
        model.isBusy || !model.transcriptPreview.isEmpty || model.pendingApproval != nil || model.lastError != nil
            || (showCooldown && (model.apiCooldownUntil.map { $0 > Date() } ?? false))
    }
    private var emptyTitle: String {
        if model.mode == .listening { return model.microphoneReady ? model.ui("Listening", "Слушаю") : model.ui("Microphone…", "Микрофон…") }
        return model.isBusy ? model.statusText : (model.profile.displayName.isEmpty ? model.ui("What’s next?", "Что сделаем?") : model.ui("Hello, ", "Здравствуйте, ") + DoppikoUserProfile.cleanName(model.profile.displayName) + ".")
    }

    var body: some View {
        Group {
            if visibleMessages.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 28) {
                            ForEach(visibleMessages) { message in
                                MessageBubble(message: message)
                                    .transition(message.role == .assistant ? .identity : .opacity.combined(with: .offset(y: 7)))
                            }
                            if !model.streamingReply.isEmpty {
                                StreamingAssistantRow(text: model.streamingReply)
                                    .id("streaming-assistant")
                            }
                            if showsTaskStatus { LiveTaskStatus(model: model, showCooldown: showCooldown) }
                            Color.clear.frame(height: 1).padding(.bottom, 16).id("bottom")
                        }
                        .padding(.horizontal, 27).padding(.top, 24)
                        .frame(maxWidth: 730).frame(maxWidth: .infinity)
                        .background(TranscriptScrollInteraction(state: scrollState)
                            .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true))
                    }
                    .scrollIndicators(.hidden)
                    .task(id: [model.currentConversationID, visibleMessages.first?.id]) {
                        // Handles the first layout and a different chat with
                        // exactly the same number of messages.
                        scrollState.resumeFollowing()
                        scrollToBottom(proxy, animated: false)
                        await Task.yield()
                        guard !Task.isCancelled, scrollState.followsLatest else { return }
                        scrollToBottom(proxy, animated: false)
                    }
                    .onChange(of: model.isConversationVisible) { _, visible in
                        if visible { scrollState.resumeFollowing(); scrollToBottom(proxy, animated: false) }
                    }
                    .onChange(of: model.messages.last?.id) { _, _ in
                        // Sending a new command opts back into its reply;
                        // incoming text respects a reader who scrolled away.
                        if model.messages.last?.role == .user { scrollState.resumeFollowing() }
                        if scrollState.followsLatest { scrollToBottom(proxy) }
                    }
                    .onChange(of: model.taskDetail) { _, _ in if scrollState.followsLatest { scrollToBottom(proxy, animated: false) } }
                    .onChange(of: model.transcriptPreview) { _, _ in if scrollState.followsLatest { scrollToBottom(proxy, animated: false) } }
                    .onChange(of: model.pendingApproval) { _, _ in if scrollState.followsLatest { scrollToBottom(proxy, animated: false) } }
                    .onChange(of: model.streamingReply) { _, reply in
                        if !reply.isEmpty && scrollState.followsLatest {
                            // Deltas update an existing row, without starting
                            // another scrolling/fading animation per token.
                            var transaction = Transaction(); transaction.animation = nil
                            withTransaction(transaction) { proxy.scrollTo("bottom", anchor: .bottom) }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !scrollState.followsLatest {
                            Button {
                                scrollState.resumeFollowing()
                                scrollToBottom(proxy)
                            } label: {
                                Label(model.ui("Latest", "К последнему"), systemImage: "arrow.down")
                                    .font(DoppikoTheme.font(11, weight: .medium))
                                    .padding(.horizontal, 13).padding(.vertical, 8)
                                    .foregroundStyle(DoppikoTheme.ink)
                                    .background(Color(white: 0.16), in: Capsule())
                            }
                            .buttonStyle(.plain).padding(.bottom, 8)
                        }
                    }
                }
            }
        }
        .animation(model.reducedMotion ? nil : .easeOut(duration: 0.24 * model.motionDurationScale), value: visibleMessages.count)
    }

    private var emptyState: some View {
        VStack(spacing: 15) {
            Spacer(minLength: 22)
            DoppikoCursorMark(size: 39, active: model.mode == .listening, reducedMotion: model.reducedMotion)
                .padding(.bottom, 8)
            HStack(spacing: 11) {
                Text(emptyTitle).font(DoppikoTheme.display(26)).tracking(-0.75).contentTransition(.opacity)
                if model.isBusy && !model.reducedMotion { ProgressView().controlSize(.small) }
            }
            Text(model.mode == .listening ? model.ui("Release ", "Отпустите ") + model.activationChord.displayName + model.ui(" to send", " для отправки") : model.isBusy ? "" : model.ui("Hold ", "Удерживайте ") + model.activationChord.displayName)
                .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                .multilineTextAlignment(.center)
            if !model.isBusy {
                if !model.isKeyConfigured {
                    Button(model.ui("Connect OpenAI", "Подключить OpenAI")) { openSettings() }
                        .buttonStyle(DoppikoButtonStyle()).padding(.top, 8)
                } else if !model.permissionsReady {
                    Button(model.ui("Mac access", "Доступ к Mac")) { openSettings() }
                        .buttonStyle(DoppikoButtonStyle()).padding(.top, 8)
                }
            }
            Spacer(minLength: 24)
            if model.lastError != nil || model.pendingApproval != nil || !model.transcriptPreview.isEmpty {
                LiveTaskStatus(model: model, showCooldown: showCooldown)
            } else if showCooldown { APICooldownBanner(model: model) }
        }
        .padding(.horizontal, 26).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        withAnimation(!animated || model.reducedMotion ? nil : .easeOut(duration: 0.18 * model.motionDurationScale)) {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

struct ChatComposer: View {
    @ObservedObject var model: AppModel
    var compact = false
    var autofocus = true
    @FocusState private var inputFocused: Bool
    private var stopAction: Bool { model.isBusy && model.mode != .listening && !model.canSend }

    var body: some View {
        VStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 11) {
                TextField(model.ui("Ask Doppiko", "Сообщение Doppiko"), text: $model.draft, axis: .vertical)
                    .font(DoppikoTheme.font(14)).textFieldStyle(.plain).lineLimit(1...6)
                    .padding(.horizontal, 5).padding(.top, 4)
                    .focused($inputFocused)
                    .onSubmit { if model.canSend { model.send() } }
                HStack(spacing: 7) {
                    Button {
                        if model.mode == .listening { model.stop() }
                        else { model.startListening(autoFinish: false) }
                    } label: {
                        Image(systemName: model.mode == .listening ? "mic.slash" : "mic")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(model.mode == .listening ? DoppikoTheme.ink : DoppikoTheme.muted)
                            .frame(width: 32, height: 32)
                            .background(model.mode == .listening ? Color.white.opacity(0.10) : .clear, in: Circle())
                            .contentTransition(model.reducedMotion ? .opacity : .symbolEffect(.replace))
                    }
                    .buttonStyle(.plain)
                    .help(model.mode == .listening ? model.ui("Cancel recording", "Отменить запись") : model.ui("Start recording", "Начать запись"))
                    .accessibilityLabel(model.mode == .listening ? model.ui("Cancel recording", "Отменить запись") : model.ui("Start recording", "Начать запись"))
                    Text(model.activationChord.displayName).font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
                        .lineLimit(1).minimumScaleFactor(0.85)
                    Spacer(minLength: 8)
                    Button {
                        if model.mode == .listening { model.finishListening() }
                        else if stopAction { model.stop() }
                        else { model.send() }
                    } label: {
                        Image(systemName: stopAction ? "stop.fill" : "arrow.up")
                            .font(.system(size: stopAction ? 11 : 14, weight: .semibold))
                            .foregroundStyle(model.isBusy || model.canSend ? Color.black : Color.white.opacity(0.76))
                            .frame(width: 32, height: 32)
                            .background(model.isBusy || model.canSend ? Color.white : Color.white.opacity(0.17), in: Circle())
                            .contentTransition(model.reducedMotion ? .opacity : .symbolEffect(.replace))
                    }
                    .buttonStyle(.plain).disabled(!model.isBusy && !model.canSend)
                    .help(model.mode == .listening ? model.ui("Send recording", "Отправить запись") : stopAction ? model.ui("Stop", "Остановить") : model.canSend ? model.ui("Send", "Отправить") : model.ui("Write a message to send", "Введите сообщение для отправки"))
                    .accessibilityLabel(model.mode == .listening ? model.ui("Send recording", "Отправить запись") : stopAction ? model.ui("Stop", "Остановить") : model.ui("Send", "Отправить"))
                }
            }
            .padding(12)
            .background(Color(hex: compact ? (inputFocused ? 0x202020 : 0x191919) : (inputFocused ? 0x252525 : 0x222222)),
                        in: RoundedRectangle(cornerRadius: compact ? 21 : 23, style: .continuous))
            .animation(model.reducedMotion ? nil : .easeOut(duration: 0.18 * model.motionDurationScale), value: model.mode)
            .animation(model.reducedMotion ? nil : .easeOut(duration: 0.18 * model.motionDurationScale), value: inputFocused)
            HStack {
                Text("Option + Space").help(model.ui("Compact view", "Компактное окно"))
                Spacer()
                Text("Esc").help(model.ui("Stop", "Остановить"))
            }.font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
        }
        .padding(.horizontal, compact ? 20 : 26).padding(.top, 8).padding(.bottom, compact ? 17 : 19)
        .frame(maxWidth: 760).frame(maxWidth: .infinity)
        .onAppear { if autofocus { inputFocused = true } }
        .onChange(of: model.isConversationVisible) { _, visible in if visible && autofocus { inputFocused = true } }
        .onChange(of: autofocus) { _, focus in if focus { inputFocused = true } }
    }
}

private struct StreamingAssistantRow: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                DoppikoCursorMark(size: 12, reducedMotion: true)
                Text("Doppiko").font(DoppikoTheme.font(11, weight: .medium)).foregroundStyle(DoppikoTheme.muted)
            }
            Text(text + " ▏").font(DoppikoTheme.font(14)).lineSpacing(5)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(DoppikoTheme.ink)
        .transaction { $0.animation = nil }
        .accessibilityLabel(text)
    }
}

struct MessageBubble: View {
    let message: ChatMessage
    var body: some View {
        Group {
            if message.role == .user {
                HStack {
                    Spacer(minLength: 36)
                    Text(message.text).font(DoppikoTheme.font(14)).lineSpacing(4)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .background(Color(hex: 0x252525), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            } else {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 7) {
                        DoppikoCursorMark(size: 12)
                        Text("Doppiko").font(DoppikoTheme.font(11, weight: .medium)).foregroundStyle(DoppikoTheme.muted)
                    }
                    Text(AICitation.attributedText(message.text, citations: message.citations))
                        .font(DoppikoTheme.font(14)).lineSpacing(5)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(DoppikoTheme.ink)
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
