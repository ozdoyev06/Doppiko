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
        .background(WorkspaceGlass(radius: 28))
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

    var body: some View {
        let session = TranscriptSessionIdentity(conversationID: model.currentConversationID,
            firstUserMessageID: model.messages.first(where: { $0.role == .user })?.id)
        ChatTranscriptContent(model: model, showCooldown: showCooldown, session: session, openSettings: openSettings)
            .id(session)
    }
}

@MainActor
private struct ChatTranscriptContent: View {
    @ObservedObject var model: AppModel
    var showCooldown = true
    var openSettings: () -> Void
    @StateObject private var scrollState: TranscriptScrollState

    init(model: AppModel, showCooldown: Bool, session: TranscriptSessionIdentity, openSettings: @escaping () -> Void) {
        self.model = model
        self.showCooldown = showCooldown
        self.openSettings = openSettings
        _scrollState = StateObject(wrappedValue: TranscriptScrollState(session: session))
    }
    private var visibleMessages: [ChatMessage] {
        Array(model.messages.drop(while: { $0.role != .user }))
    }
    private var showsTaskStatus: Bool {
        model.isBusy || !model.transcriptPreview.isEmpty || model.pendingApproval != nil || model.lastError != nil
            || !model.actionLog.isEmpty || (showCooldown && (model.apiCooldownUntil.map { $0 > Date() } ?? false))
    }
    var body: some View {
        Group {
            if visibleMessages.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 28) {
                        ForEach(visibleMessages) { message in
                            MessageBubble(model: model, message: message)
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
                .onChange(of: model.messages.last?.id) { _, _ in scrollState.contentChanged(source: "message") }
                .onChange(of: model.taskDetail) { _, _ in scrollState.contentChanged(source: "task_status") }
                .onChange(of: model.actionLog) { _, _ in scrollState.contentChanged(source: "action_log") }
                .onChange(of: model.transcriptPreview) { _, _ in scrollState.contentChanged(source: "transcript") }
                .onChange(of: model.pendingApproval) { _, _ in scrollState.contentChanged(source: "consent") }
                .onChange(of: model.streamingReply) { _, _ in scrollState.contentChanged(source: "streaming") }
                .overlay(alignment: .bottom) {
                    if !scrollState.followsLatest {
                        Button {
                            scrollState.resumeFollowing(source: "latest_button")
                        } label: {
                            Label(model.ui("Latest", "К последнему"), systemImage: "arrow.down")
                                .font(DoppikoTheme.font(11, weight: .medium))
                                .padding(.horizontal, 13).padding(.vertical, 8)
                                .foregroundStyle(DoppikoTheme.ink)
                                .background(DoppikoTheme.sidebar, in: Capsule())
                        }
                        .buttonStyle(.plain).padding(.bottom, 8)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 15) {
            Spacer(minLength: 22)
            DoppikoCursorMark(size: 24, reducedMotion: true)
            if model.isBusy {
                Text(model.statusText).font(DoppikoTheme.font(13, weight: .medium))
                    .foregroundStyle(DoppikoTheme.secondary)
            } else if !model.isKeyConfigured || !model.permissionsReady {
                let label = !model.isKeyConfigured ? model.ui("Connect OpenAI", "Подключить OpenAI") : model.ui("Mac access", "Доступ к Mac")
                Button(action: openSettings) {
                    Label(label, systemImage: !model.isKeyConfigured ? "key" : "lock.open")
                }.buttonStyle(DoppikoButtonStyle())
            }
            Spacer(minLength: 24)
            if model.lastError != nil || model.pendingApproval != nil || !model.transcriptPreview.isEmpty {
                LiveTaskStatus(model: model, showCooldown: showCooldown)
            } else if showCooldown { APICooldownBanner(model: model) }
        }
        .padding(.horizontal, 26).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ChatComposer: View {
    @ObservedObject var model: AppModel
    var compact = false
    var expandedInput = false
    var autofocus = false
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var recording: Bool { model.mode == .listening }
    private var hasDraft: Bool { !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var expanded: Bool { !compact && (expandedInput || inputFocused || hasDraft || recording) }
    private var symbol: String { recording || model.isBusy ? "stop.fill" : hasDraft ? "arrow.up" : "mic" }
    private var actionTitle: String {
        if recording { return model.ui("Send recording", "Отправить запись") }
        if model.isBusy { return model.ui("Stop", "Остановить") }
        return hasDraft ? model.ui("Send", "Отправить") : model.ui("Start recording", "Начать запись")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                TextField(model.ui("Write a request…", "Напишите запрос…"), text: $model.draft, axis: .vertical)
                    .font(.system(size: compact ? 13 : 14))
                    .textFieldStyle(.plain)
                    .lineLimit(compact ? 1...3 : 1...6)
                    .tint(DoppikoTheme.accent)
                    .focused($inputFocused)
                    .onSubmit { if !model.isBusy && model.canSend { model.send() } }
                    .padding(.vertical, compact ? 5 : 8)
                if hasDraft && !model.isBusy {
                    Button { model.startListening(autoFinish: false) } label: {
                        Image(systemName: "mic").font(.system(size: 13, weight: .semibold))
                            .frame(width: compact ? 26 : 32, height: compact ? 26 : 32)
                            .foregroundStyle(DoppikoTheme.muted)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .help(model.ui("Record voice", "Записать голос"))
                        .accessibilityLabel(model.ui("Record voice", "Записать голос"))
                }
                Button {
                    if recording { model.finishListening() }
                    else if model.isBusy { model.stop() }
                    else if hasDraft { model.send(); inputFocused = false }
                    else { model.startListening(autoFinish: false) }
                } label: {
                    Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: compact ? 25 : 32, height: compact ? 25 : 32)
                        .foregroundStyle(DoppikoTheme.accent)
                        .background(DoppikoTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain).disabled(hasDraft && !model.isBusy && !model.canSend)
                .help(actionTitle).accessibilityLabel(actionTitle)
            }
            .padding(.leading, compact ? 10 : 14).padding(.trailing, 6).padding(.vertical, compact ? 4 : 6)
        }
        .background(DoppikoTheme.canvas.opacity(0.96), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(DoppikoTheme.accent.opacity(inputFocused || recording ? 0.9 : 0.45))
                .allowsHitTesting(false)
        }
        .padding(4)
        .background(VioletComposerArtwork(active: inputFocused || recording))
        .frame(maxWidth: compact ? .infinity : 560)
        .animation(reduceMotion || model.reducedMotion ? nil : .spring(response: 0.4, dampingFraction: 0.78), value: expanded)
        .padding(.horizontal, compact ? 16 : 0).padding(.bottom, compact ? 15 : 0)
        .frame(maxWidth: .infinity)
        .onAppear { if autofocus { inputFocused = true } }
        .onChange(of: autofocus) { _, shouldFocus in if shouldFocus { inputFocused = true } }
        .onChange(of: model.isConversationVisible) { _, visible in
            if !visible { inputFocused = false }
        }
    }
}

private struct StreamingAssistantRow: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                DoppikoCursorMark(size: 12, reducedMotion: true)
                Spacer(minLength: 0)
            }
            Text(ChatPresentation.text(text) + AttributedString(" ▏")).font(DoppikoTheme.font(14)).lineSpacing(5)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(DoppikoTheme.ink)
        .transaction { $0.animation = nil }
        .accessibilityLabel(text)
    }
}

struct MessageBubble: View {
    @ObservedObject var model: AppModel
    @State private var copied = false
    @State private var revision = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: ChatMessage
    var body: some View {
        Group {
            if message.role == .user {
                HStack {
                    Spacer(minLength: 36)
                    Text(ChatPresentation.text(message.text)).font(DoppikoTheme.font(14)).lineSpacing(4)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .background(DoppikoTheme.ink.opacity(0.075), in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                }
            } else {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 7) {
                        DoppikoCursorMark(size: 12)
                        Spacer(minLength: 0)
                    }
                    Text(AICitation.formattedChatText(message.text, citations: message.citations))
                        .font(DoppikoTheme.font(14)).lineSpacing(5)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .center, spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(message.text, forType: .string)
                        copied = true
                        revision += 1
                    } label: {
                        HStack(spacing: 5) {
                            ZStack {
                                DeskGlyph(role: .copy).opacity(copied ? 0 : 1)
                                DeskGlyph(role: .check).opacity(copied ? 1 : 0)
                            }.frame(width: 16, height: 16)
                            if copied { Text(model.ui("Copied", "Скопировано")).font(.caption) }
                        }.frame(minWidth: 28, minHeight: 28)
                    }.buttonStyle(.plain).help(model.ui("Copy", "Копировать"))
                    .accessibilityLabel(copied ? model.ui("Copied", "Скопировано") : model.ui("Copy", "Копировать"))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: copied)
                    .task(id: revision) {
                        guard copied else { return }
                        do { try await Task.sleep(for: .milliseconds(1500)); copied = false } catch { }
                    }
                    Button { model.readResponse(message) } label: {
                        DeskGlyph(role: model.readingID == message.id ? .stop : .voice).frame(width: 16, height: 16)
                            .frame(width: 28, height: 28)
                    }.buttonStyle(.plain).disabled(model.isBusy && model.readingID != message.id)
                    .help(model.ui("Read aloud / stop", "Озвучить / остановить"))
                    .accessibilityLabel(model.ui("Read aloud / stop", "Озвучить / остановить"))
                    }.foregroundStyle(DoppikoTheme.secondary)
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
