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
            || (showCooldown && (model.apiCooldownUntil.map { $0 > Date() } ?? false))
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
    var autofocus = true
    @FocusState private var inputFocused: Bool
    @State private var showingObjects = false
    private var sendLabel: String {
        if model.mode == .listening { return model.ui("Send recording", "Отправить запись") }
        return stopAction ? model.ui("Stop", "Остановить") : model.ui("Send", "Отправить")
    }
    private var stopAction: Bool { model.isBusy && model.mode != .listening && !model.canSend }

    var body: some View {
        VStack(alignment: .leading, spacing: expandedInput ? 14 : 6) {
            TextField(model.ui("Ask Doppiko…", "Напишите задачу…"), text: $model.draft, axis: .vertical)
                .font(DoppikoTheme.font(compact ? 14 : 15)).textFieldStyle(.plain)
                .lineLimit(expandedInput ? 2...6 : 1...6)
                .focused($inputFocused)
                .onSubmit { if model.canSend { model.send() } }
                .padding(.horizontal, 4).padding(.top, 3)
            HStack(spacing: 6) {
                IconButton(symbol: model.mode == .listening ? "mic.slash" : "mic",
                           label: (model.mode == .listening ? model.ui("Cancel recording", "Отменить запись") : model.ui("Start recording", "Начать запись")) + " · " + model.activationChord.displayName,
                           size: 30) {
                    if model.mode == .listening { model.stop() }
                    else { model.startListening(autoFinish: false) }
                }
                IconButton(symbol: "viewfinder", label: model.ui("Select screen objects", "Выбрать объекты на экране"), size: 30) {
                    model.pickScreenObjects()
                }
                .disabled(model.isBusy)
                if !model.selectedObjectIDs.isEmpty || model.archivedObjectCount > 0 {
                    Button { showingObjects.toggle() } label: {
                        HStack(spacing: 5) {
                            if let number = model.selectedObjectIDs.first, let image = model.objectThumbnail(number) {
                                Image(nsImage:image).resizable().scaledToFill().frame(width:25,height:20).clipShape(RoundedRectangle(cornerRadius:4))
                            } else { Image(systemName:"rectangle.stack") }
                            Text(String(model.selectedObjectIDs.count)).monospacedDigit()
                        }
                        .font(DoppikoTheme.font(12)).padding(.horizontal,7).frame(height:26)
                        .background(DoppikoTheme.ink.opacity(0.07),in:Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.ui("Selected objects","Выбранные объекты") + " " + String(model.selectedObjectIDs.count))
                    .help(model.ui("Review selected objects","Посмотреть выбранные объекты"))
                    .popover(isPresented:$showingObjects) { ObjectSelectionList(model:model) }
                }
                if expandedInput { VoiceShortcutKeys(chord: model.activationChord) }
                Spacer(minLength: 8)
                Button {
                    if model.mode == .listening { model.finishListening() }
                    else if stopAction { model.stop() }
                    else { model.send() }
                } label: {
                    Image(systemName: stopAction ? "stop.fill" : "arrow.up")
                        .font(.system(size: 14, weight: .semibold)).frame(width: 31, height: 29)
                        .foregroundStyle(model.isBusy || model.canSend ? DoppikoTheme.paper : DoppikoTheme.muted)
                        .background(model.isBusy || model.canSend ? DoppikoTheme.ink : DoppikoTheme.ink.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain).disabled(!model.isBusy && !model.canSend)
                .help(sendLabel).accessibilityLabel(sendLabel)
            }
        }
        .padding(compact ? 10 : 13)
        .background(WorkspaceGlass(radius: 12, polished: true))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(DoppikoTheme.ink.opacity(inputFocused ? 0.16 : 0.075), lineWidth: 1).allowsHitTesting(false) }
        .padding(.horizontal, compact ? 16 : 0).padding(.bottom, compact ? 15 : 0)
        .frame(maxWidth: 690).frame(maxWidth: .infinity)
        .onAppear { if autofocus { inputFocused = true } }
        .onChange(of: model.isConversationVisible) { _, visible in if visible && autofocus { inputFocused = true } }
        .onChange(of: autofocus) { _, focus in if focus { inputFocused = true } }
    }
}

private struct ObjectSelectionList: View {
    @ObservedObject var model: AppModel
    @State private var archive = false
    @State private var page = 0
    private let pageSize = 12

    private var numbers: [Int] {
        if !archive { return model.selectedObjectIDs }
        let last = model.archivedObjectCount - page * pageSize
        return last > 0 ? Array((max(1,last-pageSize+1)...last).reversed()) : []
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Picker("",selection:$archive) {
                Text(model.ui("Selected","Выбрано") + " (" + String(model.selectedObjectIDs.count) + ")").tag(false)
                Text(model.ui("History","История")).tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if numbers.isEmpty {
                Text(model.ui("Select objects with the frame button or point while speaking.","Выберите объекты кнопкой с рамкой или покажите курсором во время речи."))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:72),spacing:8)],spacing:8) {
                        ForEach(numbers,id: \.self) { number in
                            Button {
                                model.toggleSelectedObject(number)
                            } label: {
                                ZStack(alignment:.bottomLeading) {
                                    if let image = model.objectThumbnail(number) {
                                        Image(nsImage:image).resizable().scaledToFit()
                                    }
                                    HStack(spacing:2) {
                                        if model.selectedObjectIDs.contains(number) { Image(systemName:"checkmark") }
                                        Text("#" + String(number)).monospacedDigit()
                                    }.font(.caption2).padding(3).foregroundStyle(.white).background(.black.opacity(0.72),in:RoundedRectangle(cornerRadius:4))
                                }.frame(maxWidth:.infinity).frame(height:58).background(.secondary.opacity(0.08),in:RoundedRectangle(cornerRadius:6))
                            }.buttonStyle(.plain).disabled(model.isBusy)
                             .accessibilityLabel((model.selectedObjectIDs.contains(number) ? model.ui("Remove object","Убрать объект") : model.ui("Add object","Добавить объект")) + " " + String(number))
                        }
                    }
                }.frame(height:min(190,CGFloat((numbers.count+2)/3)*66))
                if archive, model.archivedObjectCount > pageSize {
                    HStack {
                        Button { page -= 1 } label: { Image(systemName:"chevron.left") }.disabled(page == 0)
                        Spacer()
                        Button { page += 1 } label: { Image(systemName:"chevron.right") }.disabled((page+1) * pageSize >= model.archivedObjectCount)
                    }
                }
            }
        }.padding(14).frame(width:278)
        .onAppear { archive = model.selectedObjectIDs.isEmpty }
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
                    Text(message.text).font(DoppikoTheme.font(14)).lineSpacing(4)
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
                    Text(AICitation.attributedText(message.text, citations: message.citations))
                        .font(DoppikoTheme.font(14)).lineSpacing(5)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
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
                            }.frame(width: 15, height: 15)
                            if copied { Text(model.ui("Copied", "Скопировано")).font(.caption) }
                        }
                    }.buttonStyle(.plain).help(model.ui("Copy", "Копировать"))
                    .accessibilityLabel(copied ? model.ui("Copied", "Скопировано") : model.ui("Copy", "Копировать"))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: copied)
                    .task(id: revision) {
                        guard copied else { return }
                        do { try await Task.sleep(for: .milliseconds(1500)); copied = false } catch { }
                    }
                    Button { model.readResponse(message) } label: {
                        DeskGlyph(role: model.readingID == message.id ? .stop : .voice).frame(width: 17, height: 17)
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
