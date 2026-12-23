import SwiftUI
import Network
import UIKit
import AVFoundation
import ActivityKit
import UserNotifications
import Security

@main
struct DoppikoPhoneApp: App {
    @UIApplicationDelegateAdaptor(PhoneNotifications.self) private var notifications
    @StateObject private var link = PhoneLink()
    @State private var request = ""
    @State private var pairingTarget: PairingSelection?
    @State private var pairingCode = ""
    @State private var macAddress = ""
    @State private var fullScreen = false
    @State private var remoteKeyboard = false
    @State private var remoteText = ""
    @FocusState private var remoteTextFocused: Bool
    @State private var useMacChat = false
    @State private var phoneDraft = ""
    @State private var keyDraft = ""
    @State private var showsKeyEditor = false
    @StateObject private var remote = WristRemote()
    @StateObject private var phoneChat = StandalonePhoneChat()
    @StateObject private var speech = PhoneSpeech()
    @FocusState private var phoneFocused: Bool
    @AppStorage("doppiko.phone.selected-section") private var section: SectionTab = .chat
    @AppStorage("doppiko.phone.introduction.v1") private var introduced = false
    @State private var introPage = 0
    @StateObject private var taskActivity = PhoneTaskActivityObserver()
    @AppStorage("doppiko.phone.task-notifications") private var taskNotifications = false
    @AppStorage("doppiko.phone.task-preview") private var taskPreview = false

    private enum SectionTab: String, Hashable { case chat, mac, settings }
    @State private var showHistory = false
    @State private var copiedMessage: String?
    @State private var copyFeedback: Task<Void, Never>?
    @State private var showDevices = false
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if introduced {
                    TabView(selection: $section) {
                        NavigationStack {
                            ZStack {
                                PhoneTheme.canvas.ignoresSafeArea().onTapGesture { inputFocused = false }
                                VStack(spacing: 0) {
                                    if link.paired {
                                        Picker(PhoneCopy.text("Chat destination", "Где выполнить"), selection: $useMacChat) {
                                            Text("iPhone").tag(false)
                                            Text("Mac").tag(true)
                                        }
                                        .pickerStyle(.segmented)
                                        .padding(.horizontal, 18).padding(.bottom, 8)
                                        .onChange(of: useMacChat) { _, _ in
                                            inputFocused = false
                                            phoneFocused = false
                                            link.cancelRecording()
                                        }
                                    }
                                    if useMacChat && link.paired {
                                        connectedContent.simultaneousGesture(TapGesture().onEnded { inputFocused = false })
                                        composer()
                                    } else {
                                        standaloneChat
                                    }
                                }
                            }
                            .navigationTitle("Doppiko")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                if link.paired && useMacChat {
                                    ToolbarItem(placement: .topBarLeading) {
                                        Button { inputFocused = false; showHistory = true } label: {
                                            Label(PhoneCopy.text("History", "История"), systemImage: "clock.arrow.circlepath")
                                        }
                                    }
                                }
                            }
                        }
                        .tabItem { Label(PhoneCopy.text("Chat", "Чат"), systemImage: "text.bubble") }.tag(SectionTab.chat)

                        NavigationStack {
                            if link.paired {
                                monitor(expanded: false)
                                    .navigationTitle(link.connectedName)
                                    .navigationBarTitleDisplayMode(.inline)
                            } else {
                                pairingContent
                                    .background(PhoneTheme.canvas.ignoresSafeArea())
                                    .navigationTitle(PhoneCopy.text("Mac", "Mac"))
                            }
                        }
                        .tabItem { Label("Mac", systemImage: "display") }.tag(SectionTab.mac)

                        NavigationStack {
                            List {
                                Section(PhoneCopy.text("Connection", "Подключение")) {
                                    LabeledContent("Mac", value: link.connected ? link.connectedName : PhoneCopy.text("Offline", "Не в сети"))
                                    if link.paired {
                                        Button(PhoneCopy.text("Disconnect", "Отключить"), role: .destructive) { link.disconnect() }
                                    }
                                }
                                if link.paired {
                                    Section(PhoneCopy.text("Mac access", "Доступ к Mac")) {
                                        if let help = link.controlHelp {
                                            Label(help, systemImage: "lock")
                                        } else {
                                            Label(link.connected ? PhoneCopy.text("Control available", "Управление доступно")
                                                  : PhoneCopy.text("Mac offline", "Mac не в сети"),
                                                  systemImage: link.connected ? "lock.open" : "wifi.slash")
                                        }
                                    }
                                }
                                Section(PhoneCopy.text("Notifications", "Уведомления")) {
                                    Toggle(PhoneCopy.text("When a Mac task ends", "Когда задача на Mac завершилась"),
                                           isOn: $taskNotifications)
                                        .onChange(of: taskNotifications) { _, enabled in
                                            if enabled {
                                                Task {
                                                    let allowed = (try? await UNUserNotificationCenter.current()
                                                        .requestAuthorization(options: [.alert, .sound])) == true
                                                    if !allowed { taskNotifications = false }
                                                }
                                            }
                                        }
                                    if taskNotifications {
                                        Toggle(PhoneCopy.text("Include Mac preview on the Lock Screen", "Показывать снимок Mac на экране блокировки"),
                                               isOn: $taskPreview)
                                    }
                                }
                                Section {
                                    Toggle(PhoneCopy.text("Play Mac replies on Mac", "Озвучивать ответы на Mac"), isOn: $link.replyOnMac)
                                    Button { showsKeyEditor = true } label: {
                                        Label(PhoneCopy.text("OpenAI key on iPhone", "Ключ OpenAI на iPhone"), systemImage: "key")
                                    }
                                    ModelMenu()
                                    if phoneChat.hasKey {
                                        Button(PhoneCopy.text("Remove iPhone key", "Удалить ключ с iPhone"), role: .destructive) {
                                            speech.stop()
                                            phoneChat.removeKey()
                                        }
                                    }
                                    Button(PhoneCopy.text("Show introduction", "Показать знакомство")) { introPage = 0; introduced = false }
                                } header: {
                                    Text(PhoneCopy.text("Assistant", "Ассистент"))
                                }
                            }
                            .scrollContentBackground(.hidden)
                            .background(PhoneTheme.canvas.ignoresSafeArea())
                            .navigationTitle(PhoneCopy.text("Settings", "Настройки"))
                        }
                        .tabItem { Label(PhoneCopy.text("Settings", "Настройки"), systemImage: "slider.horizontal.3") }.tag(SectionTab.settings)
                    }
                    .onAppear { remote.start(phoneChat) }
                    .onChange(of: remote.camera) { _, opened in
                        if opened { section = .chat; useMacChat = false; phoneFocused = false }
                    }
                    .fullScreenCover(isPresented: $remote.camera) {
                        CameraView(remote: remote).ignoresSafeArea()
                    }

                    .tint(PhoneTheme.ink)
                } else {
                    introduction
                }
            }
            .foregroundStyle(PhoneTheme.ink)
            .onChange(of: section) { _, _ in
                inputFocused = false; phoneFocused = false
                link.cancelRecording()
                updateScreenSubscription()
            }
            .onChange(of: introduced) { _, _ in updateScreenSubscription() }
            .onOpenURL { url in
                guard url.scheme == "doppiko-companion" else { return }
                switch url.host {
                case "chat": useMacChat = false; section = .chat
                case "mac": section = .mac
                case "settings": section = .settings
                default: break
                }
            }
            .onChange(of: notifications.openMac) { _, open in
                if open { section = .mac; notifications.openMac = false }
            }
            .onChange(of: link.busy) { _, _ in updateMacActivity() }
            .onChange(of: link.connected) { _, _ in updateMacActivity() }
            .fullScreenCover(isPresented: $fullScreen, onDismiss: updateScreenSubscription) {
                monitor(expanded: true)
            }
            .preferredColorScheme(.dark)
            .onChange(of: link.listening) { _, recording in
                speech.setForeground(scenePhase == .active && !recording, key: StandalonePhoneChat.apiKey())
            }
            .onChange(of: link.spokenReply?.id) { _, _ in
                if let reply = link.spokenReply {
                    speakOnPhone(reply.text, id: reply.id, voice: link.speechVoice)
                    link.acknowledgeSpeech(reply.id)
                }
            }
            .overlay(alignment: .topTrailing) {
                if speech.activeID != nil && !fullScreen { stopSpeechButton.padding(.trailing, 16) }
            }
            .alert(PhoneCopy.text("OpenAI voice", "Озвучка OpenAI"), isPresented: Binding(
                get: { speech.error != nil }, set: { if !$0 { speech.error = nil } }
            )) {
                if !phoneChat.hasKey {
                    Button(PhoneCopy.text("Add key", "Добавить ключ")) { showsKeyEditor = true }
                } else {
                    Button(PhoneCopy.text("Retry", "Повторить")) { speech.resume(key: StandalonePhoneChat.apiKey()) }
                }
                Button(PhoneCopy.text("Stop", "Остановить"), role: .cancel) { speech.stop() }
            } message: {
                Text(speech.error ?? "")
            }
            .alert(PhoneCopy.text("OpenAI key", "Ключ OpenAI"), isPresented: $showsKeyEditor) {
                SecureField("sk-…", text: $keyDraft).textInputAutocapitalization(.never)
                Button(PhoneCopy.text("Cancel", "Отмена"), role: .cancel) { keyDraft = "" }
                Button(PhoneCopy.text("Save", "Сохранить")) {
                    phoneChat.updateKey(keyDraft)
                    keyDraft = ""
                    speech.resume(key: StandalonePhoneChat.apiKey())
                }
            } message: {
                Text(PhoneCopy.text("Your key is stored in this iPhone’s Keychain.", "Ключ хранится в связке ключей этого iPhone."))
            }
            .sheet(isPresented: $showHistory) { history }
            .sheet(isPresented: $showDevices, onDismiss: {
                pairingTarget = nil
                pairingCode = ""
                macAddress = ""
            }) {
                devicePicker
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }

            .onChange(of: link.paired) { _, paired in
                if !paired { fullScreen = false; useMacChat = false }
                updateScreenSubscription()
            }
            .task {
                link.start()
                updateScreenSubscription()
                speech.setForeground(scenePhase == .active, key: StandalonePhoneChat.apiKey())
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .inactive { speech.setForeground(false, key: nil) }
                if phase == .background {
                    if link.busy { taskActivity.keepCompletionInBackground() }
                    link.setForeground(false)
                    phoneFocused = false
                    inputFocused = false
                    remoteTextFocused = false
                    remoteKeyboard = false
                    speech.setForeground(false, key: nil)
                } else if phase == .active {
                    taskActivity.endBackgroundTime()
                    link.setForeground(true)
                    updateScreenSubscription()
                    speech.setForeground(!link.listening, key: StandalonePhoneChat.apiKey())
                    updateMacActivity()
                }
            }

        }
    }

    private func updateMacActivity() {
        guard link.connected else { return }
        taskActivity.update(busy: link.busy, canStart: scenePhase == .active,
                            notify: taskNotifications && scenePhase == .background,
                            preview: taskPreview ? link.screen : nil)
    }

    private func mark(_ size: CGFloat) -> some View {
        Image("GlassFold").resizable().scaledToFit()
            .frame(width: size, height: size).accessibilityHidden(true)
    }

    private var history: some View {
        NavigationStack {
            List {
                if !link.supportsHistory {
                    Text(PhoneCopy.text("Update Doppiko on Mac to sync chats.", "Обновите Doppiko на Mac, чтобы видеть историю."))
                } else if link.chats.isEmpty {
                    Text(PhoneCopy.text("No saved chats yet.", "Сохранённых чатов пока нет."))
                }
                ForEach(link.chats) { chat in
                    Button { selectChat(chat.id) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "text.bubble").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(chat.title).lineLimit(2)
                                if let date = chat.date {
                                    Text(date, style: .date).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if chat.id == link.chatID {
                                Image(systemName: "checkmark").foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 4)
                    }
                }
                if let error = link.requestError {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            .disabled(link.busy || link.sending || link.listening || !link.connected)
            .navigationTitle(PhoneCopy.text("History", "История"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(PhoneCopy.text("Done", "Готово")) { showHistory = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { selectChat(nil) } label: {
                        Label(PhoneCopy.text("New chat", "Новый чат"), systemImage: "square.and.pencil")
                    }
                    .disabled(!link.supportsHistory || !link.connected || link.busy || link.sending || link.listening)
                }
            }
        }
    }

    private func selectChat(_ id: String?) {
        Task {
            guard await link.selectChat(id) else { return }
            request = ""
            section = .chat
            showHistory = false
        }
    }

    private func updateScreenSubscription() {
        let viewing = introduced && link.paired && section == .mac
        if !viewing { remoteKeyboard = false }
        link.setScreenVisible(viewing)
    }

    private var introduction: some View {
        let titles = [PhoneCopy.text("Welcome to Doppiko", "Добро пожаловать в Doppiko"),
                      PhoneCopy.text("Chat or speak", "Пишите или говорите"),
                      PhoneCopy.text("Your Mac, up close", "Ваш Mac крупным планом")]
        let details = [PhoneCopy.text("A companion for the Mac you already use.", "Ваш помощник на iPhone и Mac."),
                       PhoneCopy.text("Your conversations stay together when you connect your Mac.", "Подключите Mac, чтобы видеть историю разговоров."),
                       PhoneCopy.text("Open the Mac tab to see its screen. Pinch to zoom.", "Откройте вкладку Mac и сведите или разведите пальцы для масштаба.")]
        let glyphs = ["bubble.left.and.bubble.right", "waveform", "display"]
        return VStack(spacing: 24) {
            Spacer()
            mark(70)
            Image(systemName: glyphs[introPage]).font(.system(size: 28, weight: .light))
                .foregroundStyle(PhoneTheme.accent).accessibilityHidden(true)
            VStack(spacing: 12) {
                Text(titles[introPage]).font(.system(.largeTitle, design: .serif)).accessibilityAddTraits(.isHeader)
                Text(details[introPage]).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .contentTransition(.opacity)
            Spacer()
            HStack(spacing: 6) {
                ForEach(0..<3) { index in
                    Capsule().fill(index == introPage ? PhoneTheme.accent : .white.opacity(0.2))
                        .frame(width: index == introPage ? 18 : 6, height: 5)
                }
            }.accessibilityHidden(true)
            Button {
                if introPage == 2 { introduced = true }
                else { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { introPage += 1 } }
            } label: {
                Label(introPage == 2 ? PhoneCopy.text("Start", "Начать") : PhoneCopy.text("Continue", "Далее"),
                      systemImage: "arrow.right")
                    .font(.headline).frame(maxWidth: 320, minHeight: 50)
            }.buttonStyle(ElasticGlassButtonStyle())
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PhoneTheme.canvas.ignoresSafeArea())
    }

    private func monitor(expanded: Bool) -> some View {
        ZStack(alignment: .top) {
            PhoneTheme.canvas.ignoresSafeArea()
            if let frame = link.screen {
                PhoneScreenViewport(image: frame, controlling: link.manualActive, paused: link.manualPaused,
                                    macPointer: link.macPointer, assistantPointer: link.assistantPointer) { kind, point, delta in
                    link.manualEvent(kind, x: point.x, y: point.y, delta: delta)
                }
                    .ignoresSafeArea(edges: expanded ? .all : [])
                    .onTapGesture { inputFocused = false }
            } else {
                ContentUnavailableView(PhoneCopy.text("Mac screen", "Экран Mac"), systemImage: "display",
                    description: Text(link.connected
                        ? PhoneCopy.text("Waiting for the Mac screen", "Ждём изображение с Mac")
                        : PhoneCopy.text("Reconnecting…", "Переподключение…")))
            }
            HStack {
                if !link.connected {
                    Label(PhoneCopy.text("Reconnecting…", "Переподключение…"), systemImage: "arrow.clockwise")
                        .font(.caption).padding(9).background(.thinMaterial, in: Capsule())
                } else if link.busy && !link.listening {
                    ShiningLabel(title: link.status).font(.caption).lineLimit(1)
                        .padding(9).background(.thinMaterial, in: Capsule())
                }
                Spacer(minLength: 8)
                if fullScreen && speech.activeID != nil { stopSpeechButton }
                Button { link.replyOnMac.toggle() } label: {
                    Label(link.replyOnMac ? PhoneCopy.text("Speech on Mac", "Озвучка на Mac") : PhoneCopy.text("Speech on iPhone", "Озвучка на iPhone"),
                          systemImage: link.replyOnMac ? "hifispeaker" : "iphone")
                        .labelStyle(.iconOnly).font(.system(size: 18, weight: .medium))
                        .frame(width: 48, height: 48).background(.thinMaterial, in: Circle())
                }.buttonStyle(.plain)
                if link.manualActive {
                    Button { inputFocused = false; remoteKeyboard.toggle() } label: {
                        Label(PhoneCopy.text("Mac keyboard", "Клавиатура Mac"), systemImage: "keyboard")
                            .labelStyle(.iconOnly).font(.system(size: 19, weight: .medium)).frame(width: 48, height: 48)
                            .background(.thinMaterial, in: Circle())
                    }.buttonStyle(.plain)
                }
                Button {
                    if link.manualActive || link.manualCode != nil {
                        link.stopManual()
                        remoteKeyboard = false
                    } else {
                        inputFocused = false
                        Task { await link.startManual() }
                    }
                } label: {
                    Label(link.manualActive ? PhoneCopy.text("End control", "Завершить управление") : PhoneCopy.text("Take control", "Взять управление"),
                          systemImage: link.manualActive ? "cursorarrow.rays" : "cursorarrow")
                        .labelStyle(.iconOnly).font(.system(size: 19, weight: .medium)).frame(width: 48, height: 48)
                        .foregroundStyle(link.manualActive ? PhoneTheme.accent : PhoneTheme.ink)
                        .background(.thinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!link.connected || !link.controlStateKnown || link.controlBlocker != nil)
                Button { inputFocused = false; fullScreen.toggle() } label: {
                    Label(expanded ? PhoneCopy.text("Close full screen", "Выйти из полноэкранного режима") : PhoneCopy.text("Full screen", "Во весь экран"),
                          systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .labelStyle(.iconOnly).font(.system(size: 19, weight: .medium)).frame(width: 48, height: 48)
                        .background(.thinMaterial, in: Circle())
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 14).padding(.top, 4)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let code = link.manualCode {
                    VStack(spacing: 4) {
                        Text(code).font(.title2.monospacedDigit())
                        Text(PhoneCopy.text("Compare the code on your Mac, then approve there.", "Сравните код и подтвердите на Mac."))
                            .font(.caption)
                    }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if let note = link.controlStateKnown ? (link.controlHelp ?? link.manualError) : nil {
                    Label(note, systemImage: "lock").font(.caption)
                        .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 14)
                } else if link.manualPaused {
                    Label(PhoneCopy.text("Doppiko is using Mac controls", "Doppiko управляет Mac"), systemImage: "pause.circle")
                        .font(.caption).padding(8).background(.regularMaterial, in: Capsule())
                }
                if link.manualActive && remoteKeyboard { macKeyboard }
                else { composer() }
            }.padding(.bottom, 4)
        }
    }

    private var macKeyboard: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField(PhoneCopy.text("Type on your Mac", "Текст для Mac"), text: $remoteText)
                    .focused($remoteTextFocused).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.send).onSubmit { sendMacText() }
                Button { sendMacText() } label: {
                    Label(PhoneCopy.text("Send text to Mac", "Ввести текст на Mac"), systemImage: "arrow.up")
                        .labelStyle(.iconOnly).font(.system(size: 19, weight: .semibold)).frame(width: 46, height: 44)
                }.buttonStyle(.borderedProminent).disabled(remoteText.isEmpty)
            }
            HStack {
                macKey("escape", "Esc")
                macKey("tab", "Tab")
                macKey("delete", "⌫")
                macKey("left", "←")
                macKey("right", "→")
                macKey("return", "↵")
            }.font(.caption.monospaced())
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .onAppear { remoteTextFocused = true }
        .onDisappear { remoteTextFocused = false }
    }

    private func macKey(_ name: String, _ label: String) -> some View {
        Button { link.manualEvent("key", text: name) } label: {
            Text(label).font(.system(size: 16, weight: .medium, design: .monospaced))
                .frame(maxWidth: .infinity, minHeight: 42)
        }.buttonStyle(.plain)
            .background(PhoneTheme.card, in: RoundedRectangle(cornerRadius: 8))
    }

    private func sendMacText() {
        guard link.manualActive, !remoteText.isEmpty else { return }
        let text = String(remoteText.prefix(240))
        link.manualEvent("text", text: text)
        remoteText.removeFirst(text.count)
    }

    private var standaloneChat: some View {
        VStack(spacing: 0) {
            HStack {
                ModelMenu().disabled(phoneChat.busy)
                Spacer()
                if let photo = phoneChat.photo {
                    Image(uiImage: photo).resizable().scaledToFill().frame(width: 46, height: 46).clipShape(RoundedRectangle(cornerRadius: 10))
                    Button { phoneChat.photo = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Удалить фото").disabled(phoneChat.busy)
                }
                Button { remote.openCamera() } label: { Image(systemName: "camera").frame(width: 44, height: 44) }
                    .disabled(phoneChat.busy || link.listening)
            }.padding(.horizontal, 16)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if phoneChat.messages.isEmpty {
                            VStack(alignment: .leading, spacing: 16) {
                                chatWelcome
                                if !phoneChat.hasKey {
                                    Button { showsKeyEditor = true } label: {
                                        Label(PhoneCopy.text("Add OpenAI key", "Добавить ключ OpenAI"), systemImage: "key")
                                    }.buttonStyle(.plain).font(.system(size: 12))
                                        .foregroundStyle(PhoneTheme.muted)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 38)
                        }
                        ForEach(phoneChat.messages) { message in
                            messageBubble(message.role, message.text, id: message.id.uuidString).id(message.id)
                        }
                        if !phoneChat.streaming.isEmpty {
                            messageBubble("assistant", phoneChat.streaming, id: nil).id("phone-thinking")
                        } else if phoneChat.busy {
                            let status = phoneChat.voicePreview.isEmpty
                                ? PhoneCopy.text("Thinking…", "Думаю…") : phoneChat.voicePreview
                            ShiningLabel(title: status).font(.footnote).id("phone-thinking")
                        }
                        if let error = phoneChat.error ?? link.recordingError {
                            Text(error).font(.footnote).foregroundStyle(.secondary)
                        }
                    }.padding(18)
                }
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(TapGesture().onEnded { phoneFocused = false })
                .onChange(of: phoneChat.messages.last?.id, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
                .onChange(of: phoneChat.busy) { _, busy in
                    if busy { proxy.scrollTo("phone-thinking", anchor: .bottom) }
                }
                .onChange(of: phoneChat.streaming) { _, value in
                    if !value.isEmpty && !phoneFocused { proxy.scrollTo("phone-thinking", anchor: .bottom) }
                }
            }
            let draft = phoneDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = draft.isEmpty && phoneChat.photo != nil ? PhoneCopy.text("Describe this photo", "Опиши это фото") : draft
            let symbol = link.listening ? "stop.fill" : text.isEmpty ? "mic" : "arrow.up"
            composerShell(focused: phoneFocused || link.listening) {
                HStack(spacing: 6) {
                    if link.listening {
                        recordingWave
                    } else {
                        TextField(PhoneCopy.text("Write a request…", "Напишите запрос…"), text: $phoneDraft, prompt: Text(PhoneCopy.text("Write a request…", "Напишите запрос…"))
                                .foregroundStyle(PhoneTheme.muted.opacity(0.8)), axis: .vertical)
                            .font(.subheadline).textFieldStyle(.plain).tint(PhoneTheme.accent)
                            .lineLimit(1...6).focused($phoneFocused)
                            .padding(.vertical, 9)
                        if !text.isEmpty && !phoneChat.busy {
                            composerAction(symbol: "mic", label: PhoneCopy.text("Record voice", "Записать голос"), primary: false) {
                                startPhoneVoice()
                            }.disabled(link.sending)
                        }
                    }
                    composerAction(symbol: symbol, label: link.listening ? PhoneCopy.text("Send recording", "Отправить запись")
                        : text.isEmpty ? PhoneCopy.text("Record voice", "Записать голос") : PhoneCopy.text("Send message", "Отправить сообщение")) {
                        if link.listening || text.isEmpty { startPhoneVoice(); return }
                        guard phoneChat.hasKey else { showsKeyEditor = true; return }
                        speech.stop()
                        phoneDraft = ""
                        phoneFocused = false
                        Task { _ = await phoneChat.send(text) }
                    }.disabled(phoneChat.busy || link.sending)
                }
            }
        }
    }

    private func startPhoneVoice() {
        guard phoneChat.hasKey else { showsKeyEditor = true; return }
        if !link.listening { speech.stop() }
        phoneFocused = false
        Task {
            await link.toggleListening { audio in
                if let reply = await phoneChat.sendRecording(audio), !link.listening {
                    speakOnPhone(reply.text, id: reply.id.uuidString, voice: "marin")
                }
            }
        }
    }

    private var pairingContent: some View {
        VStack {
            Spacer()
            Button { showDevices = true } label: {
                Label(PhoneCopy.text("Connect to Mac", "Подключить Mac"), systemImage: "laptopcomputer")
                    .font(.headline)
                    .frame(maxWidth: 320, minHeight: 50)
            }
            .buttonStyle(ElasticGlassButtonStyle())
            .padding(.bottom, 38)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var devicePicker: some View {
        NavigationStack {
            Group {
                if let selection = pairingTarget {
                    ScrollView { pairingSheet(selection.endpoint) }
                        .scrollDismissesKeyboard(.interactively)
                        .task(id: selection.id) {
                            if let endpoint = selection.endpoint { await link.beginPairing(endpoint) }
                        }
                } else {
                    List {
                        Section(PhoneCopy.text("Macs on this network", "Mac в этой сети")) {
                            if link.macs.isEmpty {
                                Label(PhoneCopy.text("Open Doppiko on a Mac connected to this Wi-Fi network.",
                                                     "Откройте Doppiko на Mac в этой же сети Wi-Fi."), systemImage: "wifi")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(link.macs, id: \.endpoint) { mac in
                                Button { selectMac(mac.endpoint) } label: {
                                    Label(serviceName(mac), systemImage: "laptopcomputer")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        Section {
                            Button { link.refreshDiscovery() } label: {
                                Label(PhoneCopy.text("Refresh search", "Обновить поиск"), systemImage: "arrow.clockwise")
                            }
                            Button { selectMac(nil) } label: {
                                Label(PhoneCopy.text("Enter address", "Ввести адрес"), systemImage: "network")
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(PhoneTheme.canvas.ignoresSafeArea())
            .navigationTitle(PhoneCopy.text("Connect to Mac", "Подключить Mac"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if pairingTarget != nil {
                        Button(PhoneCopy.text("Back", "Назад")) { pairingTarget = nil }
                            .disabled(link.connecting)
                    } else {
                        Button(PhoneCopy.text("Close", "Закрыть")) { showDevices = false }
                    }
                }
            }
        }
    }

    private func selectMac(_ endpoint: NWEndpoint?) {
        macAddress = ""
        pairingCode = ""
        pairingTarget = PairingSelection(endpoint: endpoint)
    }

    private var macChatEmpty: Bool {
        !link.messages.contains(where: { $0.role == "user" }) && link.streaming.isEmpty
    }

    private var chatWelcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            mark(66)
            Text(PhoneCopy.text("How can I help?", "Чем помочь?"))
                .font(.system(size: 38, weight: .regular, design: .serif)).tracking(-1)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var connectedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                ShiningLabel(title: link.requestError ?? link.status, active: link.busy && link.requestError == nil).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76)).lineLimit(3)
                Spacer(minLength: 4)
                if link.busy {
                    Button { Task { await link.stopTask() } } label: {
                        Label(PhoneCopy.text("Stop", "Стоп"), systemImage: "stop.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.84))
                            .padding(.horizontal, 11).padding(.vertical, 7)
                            .background(.white.opacity(0.08), in: Capsule())
                    }.buttonStyle(.plain).accessibilityLabel(PhoneCopy.text("Stop task", "Остановить задачу"))
                }
            }.padding(.horizontal, 20).padding(.top, 4)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if macChatEmpty {
                            VStack(alignment: .leading, spacing: 18) {
                                chatWelcome
                                ForEach([PhoneCopy.text("Explain my screen", "Объясни экран"),
                                         PhoneCopy.text("Compare two items", "Сравни два объекта"),
                                         PhoneCopy.text("Help me draw", "Помоги с рисунком")], id: \.self) { title in
                                    Button(title) { request = title }
                                        .buttonStyle(.plain).font(.system(size: 13))
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(.white.opacity(0.08), in: Capsule())
                                }
                            }.padding(.top, 35)
                        }
                        ForEach(link.messages.contains(where: { $0.role == "user" }) ? Array(link.messages.suffix(36)) : []) { message in
                            messageBubble(message.role, message.text, id: message.id, voice: link.speechVoice).id(message.id)
                        }
                        if !link.streaming.isEmpty { messageBubble("assistant", link.streaming, id: nil).id("streaming-message") }
                    }.padding(.horizontal, 18).padding(.vertical, 12)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: link.messages.last?.id, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
                .onChange(of: link.messages.count) { _, _ in
                    if let last = link.messages.last { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                .onChange(of: link.streaming) { _, value in
                    if !value.isEmpty { withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("streaming-message", anchor: .bottom) } }
                }
            }
        }
        .padding(.top, 6).frame(maxHeight: .infinity, alignment: .top)
    }

    private func messageBubble(_ role: String, _ text: String, id: String?, voice: String = "marin") -> some View {
        let isUser = role == "user"
        return VStack(alignment: isUser ? .trailing : .leading, spacing: 3) {
            if !isUser { mark(12).padding(.bottom, 5) }
            Group {
                if id != nil { SelectablePhoneText(value: text) }
                else { Text(ChatPresentation.text(text)).font(.subheadline).lineSpacing(5) }
            }
            .padding(.horizontal, isUser ? 16 : 0).padding(.vertical, isUser ? 12 : 0)
            .background(isUser ? PhoneTheme.ink.opacity(0.075) : .clear,
                        in: RoundedRectangle(cornerRadius: 19))
            if let id {
                HStack(alignment: .center, spacing: 0) {
                    Button {
                        UIPasteboard.general.string = text
                        copiedMessage = id
                        copyFeedback?.cancel()
                        copyFeedback = Task {
                            do { try await Task.sleep(for: .milliseconds(1500)); copiedMessage = nil }
                            catch { }
                        }
                    } label: {
                        Image(systemName: copiedMessage == id ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(copiedMessage == id ? PhoneCopy.text("Copied", "Скопировано") : PhoneCopy.text("Copy", "Копировать"))
                    if !isUser {
                        Button {
                            if speech.activeID == id { speech.stop() }
                            else { speakOnPhone(text, id: id, voice: voice) }
                        } label: {
                            Image(systemName: speech.activeID == id ? "stop.fill" : "waveform")
                                .contentTransition(.symbolEffect(.replace))
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel(speech.activeID == id ? PhoneCopy.text("Stop playing", "Остановить озвучку") : PhoneCopy.text("Read aloud", "Озвучить"))
                        .disabled(link.listening)
                    }
                }.buttonStyle(.plain).font(.subheadline.weight(.medium)).foregroundStyle(PhoneTheme.muted)
            }
        }
        .padding(.leading, isUser ? 34 : 0)
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .foregroundStyle(PhoneTheme.ink)
    }

    private func speakOnPhone(_ text: String, id: String, voice: String) {
        speech.enqueue(text, id: id, voice: voice, key: StandalonePhoneChat.apiKey())
    }

    private var stopSpeechButton: some View {
        Button { speech.stop() } label: {
            Label(PhoneCopy.text("Stop voice", "Остановить озвучку"), systemImage: "speaker.slash")
                .labelStyle(.iconOnly).font(.system(size: 16, weight: .medium))
                .frame(width: 44, height: 44).background(.thinMaterial, in: Circle())
        }.buttonStyle(.plain)
    }

    private func toggleMacRecording() async {
        if !link.listening { speech.stop() }
        await link.toggleListening()
    }

    private func composer() -> some View {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let symbol = link.listening || link.busy ? "stop.fill" : text.isEmpty ? "mic" : "arrow.up"
        let label = link.listening ? PhoneCopy.text("Send recording", "Отправить запись")
            : link.busy ? PhoneCopy.text("Stop task", "Остановить задачу")
            : text.isEmpty ? PhoneCopy.text("Start recording", "Начать запись")
            : PhoneCopy.text("Send message", "Отправить сообщение")
        return composerShell(focused: inputFocused || link.listening) {
            VStack(alignment: .leading, spacing: 0) {
                if let detail = link.recordingError ?? (link.transcriptPreview.isEmpty ? nil : link.transcriptPreview) {
                    Text(detail).font(.caption).foregroundStyle(PhoneTheme.muted)
                        .lineLimit(1).padding(.top, 7)
                }
                HStack(spacing: 6) {
                    if link.listening {
                        recordingWave
                    } else {
                        TextField(PhoneCopy.text("Write a request…", "Напишите запрос…"), text: $request, prompt: Text(PhoneCopy.text("Write a request…", "Напишите запрос…"))
                                    .foregroundStyle(PhoneTheme.muted.opacity(0.8)), axis: .vertical)
                            .font(.subheadline).textFieldStyle(.plain)
                            .lineLimit(1...6).padding(.vertical, 9)
                            .tint(PhoneTheme.accent).focused($inputFocused)
                            .disabled(link.busy || link.sending || !link.connected)
                        if !text.isEmpty && !link.busy {
                            composerAction(symbol: "mic", label: PhoneCopy.text("Record voice", "Записать голос"), primary: false) {
                                inputFocused = false
                                Task { await toggleMacRecording() }
                            }.disabled(!link.connected || link.sending)
                        }
                    }
                    composerAction(symbol: symbol, label: label) {
                        inputFocused = false
                        Task {
                            if link.listening { await toggleMacRecording() }
                            else if link.busy { await link.stopTask() }
                            else if text.isEmpty { await toggleMacRecording() }
                            else if await link.send(text), request.trimmingCharacters(in: .whitespacesAndNewlines) == text { request = "" }
                        }
                    }.disabled(!link.connected || link.sending)
                }
            }
        }
    }

    private var recordingWave: some View {
        HStack(spacing: 4) {
            ForEach(Array([0.45, 0.72, 1.0, 0.72, 0.45].enumerated()), id: \.offset) { _, weight in
                Capsule().fill(PhoneTheme.accent)
                    .frame(width: 3, height: 5 + link.microphoneLevel * weight * 20)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 44)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: link.microphoneLevel)
        .accessibilityLabel(PhoneCopy.text("Microphone active", "Микрофон включён"))
    }

    private func composerShell<Content: View>(focused: Bool, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.leading, 13).padding(.trailing, 4).padding(.vertical, 3)
            .background(PhoneTheme.canvas.opacity(0.96), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(PhoneTheme.accent.opacity(focused ? 0.9 : 0.45))
                    .allowsHitTesting(false)
            }
            .padding(4)
            .background(VioletComposerArtwork(active: focused))
            .frame(maxWidth: 560)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
    }

    private func composerAction(symbol: String, label: String, primary: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.subheadline.weight(.semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 34, height: 34)
                .foregroundStyle(primary ? PhoneTheme.accent : PhoneTheme.muted)
                .background {
                    if primary {
                        RoundedRectangle(cornerRadius: 7).fill(PhoneTheme.accent.opacity(0.12))
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func pairingSheet(_ endpoint: NWEndpoint?) -> some View {
        let target = endpoint ?? manualEndpoint
        return VStack(alignment: .leading, spacing: 18) {
            Text(PhoneCopy.text("Connect your Mac", "Подключить Mac"))
                .font(.system(size: 25, weight: .medium)).tracking(-0.5)
            Text(PhoneCopy.text("Enter the one-time code shown on your Mac.",
                                "Введите одноразовый код, показанный на Mac."))
                .font(.system(size: 14)).lineSpacing(3).foregroundStyle(.white.opacity(0.58))
            if endpoint == nil {
                Text(PhoneCopy.text("Use your Mac’s local IP or its private VPN IP on another network.", "Введите локальный IP Mac или его IP в приватной VPN для подключения из другой сети."))
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("100.90.80.70:47629", text: $macAddress)
                    .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never)
                    .padding(14).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))

                Button(PhoneCopy.text("Request code", "Запросить код")) {
                    if let target { selectMac(target) }
                }
                .disabled(target == nil || link.connecting)

            }
            if endpoint != nil {
            TextField("000000", text: $pairingCode).keyboardType(.numberPad)
                .font(.system(size: 28, weight: .medium, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center).padding(15)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 0.8))
                .onChange(of: pairingCode) { _, value in
                    pairingCode = String(value.filter(\.isNumber).prefix(6))
                }
            Button(PhoneCopy.text("Connect", "Подключить")) {
                guard let target else { return }
                Task { await link.connect(target, code: pairingCode); if link.paired { showDevices = false } }
            }
            .font(.system(size: 16, weight: .medium)).foregroundStyle(.black)
            .frame(maxWidth: .infinity).padding(14).background(.white, in: Capsule())
            .disabled(pairingCode.count != 6 || target == nil || link.connecting)
            .opacity(pairingCode.count == 6 ? 1 : 0.42)
            .accessibilityHint(PhoneCopy.text("Enter the six-digit code shown in Doppiko settings on your Mac",
                                              "Введите шестизначный код, показанный в настройках Doppiko на Mac"))
            }
            if link.connecting { ProgressView() }
            Text(link.status).font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(24).padding(.top, 12)
        .presentationBackground(.ultraThinMaterial)
    }

    private func serviceName(_ result: NWBrowser.Result) -> String {
        if case let .service(name, _, _, _) = result.endpoint { return name }
        return "Doppiko Mac"
    }

    private var manualEndpoint: NWEndpoint? {
        PhoneLink.directEndpoint(macAddress)
    }

    private struct PairingSelection: Identifiable {
        let id = UUID()
        let endpoint: NWEndpoint?
    }
}

private enum PhoneTheme {
    static let canvas = Color(red: 11/255, green: 12/255, blue: 15/255)
    static let card = Color(red: 20/255, green: 22/255, blue: 28/255)
    static let ink = Color(red: 242/255, green: 243/255, blue: 246/255)
    static let accent = Color(red: 163/255, green: 178/255, blue: 1)
    static let muted = Color(red: 197/255, green: 199/255, blue: 207/255)
    static let line = ink.opacity(0.12)
}

private struct SelectablePhoneText: UIViewRepresentable {
    let value: String
    @Environment(\.dynamicTypeSize) private var dynamicType

    final class TextView: UITextView {
        var lastValue: String?
        var lastFont: UIFont?
    }

    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.linkTextAttributes = [.foregroundColor: UIColor(PhoneTheme.accent), .underlineStyle: NSUnderlineStyle.single.rawValue]
        return view
    }

    func updateUIView(_ view: TextView, context: Context) {
        _ = dynamicType
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        guard view.lastValue != value || view.lastFont != font else { return }
        view.lastValue = value
        view.lastFont = font
        let rendered = ChatPresentation.text(value)
        let formatted = NSMutableAttributedString(string: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        for run in rendered.runs {
            let intent = run.inlinePresentationIntent ?? []
            var traits: UIFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
            if intent.contains(.emphasized) { traits.insert(.traitItalic) }
            let adjusted: UIFont
            if intent.contains(.code) { adjusted = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular) }
            else if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                adjusted = UIFont(descriptor: descriptor, size: font.pointSize)
            } else { adjusted = font }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: adjusted, .foregroundColor: UIColor(PhoneTheme.ink), .paragraphStyle: paragraph
            ]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            formatted.append(NSAttributedString(string: String(rendered[run.range].characters), attributes: attributes))
        }
        view.attributedText = formatted
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TextView, context: Context) -> CGSize? {
        guard let available = proposal.width, available > 0 else { return nil }
        let bounds = uiView.attributedText.boundingRect(with: CGSize(width: available, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let width = min(available, max(1, ceil(bounds.width) + 1))
        let height = ceil(uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        return CGSize(width: width, height: height)
    }
}

private struct AdaptiveGlassSurface<S: Shape>: ViewModifier {
    let shape: S

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content.background(.white.opacity(0.065), in: shape)
        }
        #else
            content.background(.white.opacity(0.065), in: shape)
        #endif
    }
}

enum PhoneCopy {
    private static var isRussian: Bool {
        (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("ru")
    }

    static func text(_ english: String, _ russian: String) -> String {
        isRussian ? russian : english
    }
}

private struct ShiningLabel: View {
    let title: String
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if active && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
                let phase = frame.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
                label.overlay {
                    GeometryReader { geometry in
                        let width = geometry.size.width
                        LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: width * 0.76)
                            .rotationEffect(.degrees(-20))
                            .offset(x: width * (2 * phase - 0.85))
                    }.mask { label }.allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        } else {
            label
        }
    }

    private var label: some View { Text(title).foregroundStyle(.white.opacity(0.68)) }
}

private struct ElasticGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ElasticGlassButton(configuration: configuration)
    }
}

private struct ElasticGlassButton: View {
    let configuration: ButtonStyleConfiguration
    @GestureState private var drag: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        surface
            .scaleEffect(x: reduceMotion ? 1 : 1 + min(abs(drag.width) / 440, 0.14),
                         y: reduceMotion ? 1 : 1 + min(abs(drag.height) / 300, 0.18))
            .offset(x: reduceMotion ? 0 : resisted(drag.width), y: reduceMotion ? 0 : resisted(drag.height))
            .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.66), value: drag)
            .simultaneousGesture(DragGesture(minimumDistance: 6).updating($drag) { gesture, state, _ in
                state = gesture.translation
            })
    }

    @ViewBuilder private var surface: some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            configuration.label.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            configuration.label.background(.thinMaterial, in: Capsule())
                .opacity(configuration.isPressed ? 0.76 : 1)
        }
        #else
            configuration.label.background(.thinMaterial, in: Capsule())
                .opacity(configuration.isPressed ? 0.76 : 1)
        #endif
    }

    private func resisted(_ amount: CGFloat) -> CGFloat {
        max(-16, min(16, amount * 0.22))
    }
}

private struct PhoneScreenViewport: UIViewRepresentable {
    let image: UIImage
    var controlling: Bool
    var paused: Bool
    var macPointer: CGPoint?
    var assistantPointer: CGPoint?
    var event: (String, CGPoint, Double) -> Void

    final class Canvas: UIScrollView, UIScrollViewDelegate {
        let frameView = UIImageView()
        var event: ((String, CGPoint, Double) -> Void)?
        private let cursor = UIImageView(image: UIImage(systemName: "cursorarrow"))
        private let macCursor = UIImageView(image: UIImage(systemName: "cursorarrow"))
        private let assistantCursor = UIImageView(image: UIImage(named: "GlassFold"))
        private var cursorPoint: CGPoint?
        private var macPoint: CGPoint?
        private var assistantPoint: CGPoint?
        private var lastSize = CGSize.zero
        private var lastScrollY: CGFloat = 0
        private lazy var tapInput = UITapGestureRecognizer(target: self, action: #selector(inputTap(_:)))
        private lazy var moveInput = UIPanGestureRecognizer(target: self, action: #selector(inputMove(_:)))
        private lazy var dragInput = UILongPressGestureRecognizer(target: self, action: #selector(inputDrag(_:)))
        private lazy var scrollInput = UIPanGestureRecognizer(target: self, action: #selector(inputScroll(_:)))

        init() {
            super.init(frame: .zero)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 5
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            frameView.contentMode = .scaleAspectFit
            addSubview(frameView)
            cursor.tintColor = UIColor(red: 0.64, green: 0.70, blue: 1, alpha: 1)
            macCursor.tintColor = .white
            for (view, size) in [(macCursor, CGFloat(14)), (assistantCursor, 21), (cursor, 26)] {
                view.bounds.size = CGSize(width: size, height: size)
                view.contentMode = .scaleAspectFit
                view.layer.shadowColor = UIColor.black.cgColor
                view.layer.shadowOpacity = 0.88
                view.layer.shadowRadius = 2
                view.isUserInteractionEnabled = false
                view.isHidden = true
                addSubview(view)
            }
            moveInput.maximumNumberOfTouches = 1
            scrollInput.minimumNumberOfTouches = 2
            scrollInput.maximumNumberOfTouches = 2
            dragInput.minimumPressDuration = 0.32
            tapInput.require(toFail: dragInput)
            moveInput.require(toFail: dragInput)
            dragInput.numberOfTouchesRequired = 1
            dragInput.allowableMovement = 12
            if let pinchGestureRecognizer { scrollInput.require(toFail: pinchGestureRecognizer) }
            for recognizer in [tapInput, moveInput, dragInput, scrollInput] { addGestureRecognizer(recognizer) }
            setControlling(false)
        }

        required init?(coder: NSCoder) { nil }

        func setControlling(_ enabled: Bool) {
            for recognizer in [tapInput, moveInput, dragInput, scrollInput] where recognizer.isEnabled != enabled {
                recognizer.isEnabled = enabled
            }
            if panGestureRecognizer.isEnabled == enabled { panGestureRecognizer.isEnabled = !enabled }
            if !enabled { cursorPoint = nil }
            updateCursors()
        }

        private var imageRect: CGRect {
            guard let image = frameView.image else { return .zero }
            return AVMakeRect(aspectRatio: image.size, insideRect: frameView.bounds)
        }

        func setPointers(mac: CGPoint?, assistant: CGPoint?, paused: Bool) {
            macPoint = mac
            assistantPoint = assistant
            cursor.alpha = paused ? 0.58 : 1
            updateCursors()
        }

        private func updateCursors() {
            func place(_ marker: UIImageView, at point: CGPoint?, anchor: CGPoint) {
                marker.isHidden = point == nil
                guard let point else { return }
                let rect = imageRect
                let position = CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
                let tip = frameView.convert(position, to: self)
                marker.center = CGPoint(x: tip.x + marker.bounds.width * (0.5 - anchor.x),
                                        y: tip.y + marker.bounds.height * (0.5 - anchor.y))
                bringSubviewToFront(marker)
            }
            place(macCursor, at: macPoint, anchor: CGPoint(x: 0.26, y: 0.12))
            place(assistantCursor, at: assistantPoint, anchor: CGPoint(x: 0.18, y: 0.16))
            place(cursor, at: cursorPoint, anchor: CGPoint(x: 0.26, y: 0.12))
        }

        private func send(_ kind: String, at location: CGPoint, clamp: Bool = false, delta: Double = 0) {
            let rect = imageRect
            guard rect.width > 0, rect.height > 0, clamp || rect.contains(location) else { return }
            let point = CGPoint(x: min(1, max(0, (location.x - rect.minX) / rect.width)),
                                y: min(1, max(0, (location.y - rect.minY) / rect.height)))
            cursorPoint = point
            updateCursors()
            event?(kind, point, delta)
        }

        @objc private func inputTap(_ gesture: UITapGestureRecognizer) {
            if gesture.state == .ended { send("click", at: gesture.location(in: frameView)) }
        }

        @objc private func inputMove(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .changed || gesture.state == .began {
                send("move", at: gesture.location(in: frameView), clamp: true)
            }
        }

        @objc private func inputDrag(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: send("hold", at: gesture.location(in: frameView))
            case .changed: send("move", at: gesture.location(in: frameView), clamp: true)
            case .ended, .cancelled, .failed: event?("release", .zero, 0)
            default: break
            }
        }

        @objc private func inputScroll(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { lastScrollY = 0 }
            if gesture.state == .changed {
                let y = gesture.translation(in: self).y
                send("scroll", at: gesture.location(in: frameView), clamp: true, delta: Double(y - lastScrollY))
                lastScrollY = y
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if lastSize != bounds.size {
                lastSize = bounds.size
                setZoomScale(1, animated: false)
                frameView.frame = CGRect(origin: .zero, size: bounds.size)
                contentSize = bounds.size
            }
            updateCursors()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { frameView }
    }

    func makeUIView(context: Context) -> Canvas { Canvas() }
    func updateUIView(_ view: Canvas, context: Context) {
        view.frameView.image = image
        view.event = event
        view.setControlling(controlling)
        view.setPointers(mac: macPointer, assistant: assistantPointer, paused: paused)
    }
}

@MainActor
final class StandalonePhoneChat: ObservableObject {
    struct Entry: Identifiable, Codable {
        let id: UUID
        let role: String
        let text: String

        init(role: String, text: String) {
            self.id = UUID()
            self.role = role
            self.text = text
        }
    }

    @Published private(set) var messages: [Entry]
    @Published private(set) var hasKey: Bool
    @Published private(set) var busy = false
    @Published private(set) var streaming = ""
    @Published private(set) var voicePreview = ""
    @Published private(set) var error: String?

    private static let historyKey = "doppiko.phone.local-chat"
    private static let keyQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.doppiko.phone.openai",
        kSecAttrAccount as String: "user"
    ]

    init() {
        messages = UserDefaults.standard.data(forKey: Self.historyKey)
            .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        hasKey = Self.apiKey() != nil
    }

    static func apiKey() -> String? {
        var query = keyQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func updateKey(_ rawValue: String) {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let data = Data(value.utf8)
        var status = SecItemUpdate(Self.keyQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.keyQuery
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        hasKey = Self.apiKey() != nil
        error = status == errSecSuccess ? nil : PhoneCopy.text("Could not save the key", "Не удалось сохранить ключ")
    }

    func removeKey() {
        SecItemDelete(Self.keyQuery as CFDictionary)
        hasKey = Self.apiKey() != nil
    }

    @Published var photo: UIImage?
    func showError(_ message: String) { error = message }

    func send(_ text: String) async -> Entry? { await submit(text: text) }
    func sendRecording(_ audio: Data) async -> Entry? { await submit(audio: audio) }

    func submit(text: String? = nil, audio: Data? = nil, wrist: ChatModel? = nil, includePhoto: Bool = true) async -> Entry? {
        let model = wrist ?? UserDefaults.standard.string(forKey: "chat.model").flatMap(ChatModel.init) ?? .terra
        let attachment = includePhoto ? photo : nil
        guard !busy, let key = Self.apiKey() else { return nil }
        busy = true
        error = nil
        streaming = ""
        voicePreview = ""
        defer { busy = false; streaming = ""; voicePreview = "" }
        do {
            let prompt: String
            if let text { prompt = text }
            else if let audio { prompt = try await transcribe(audio, key: key) }
            else { return nil }
            messages.append(Entry(role: "user", text: prompt))
            saveHistory()

            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!, timeoutInterval: 45)
            request.httpMethod = "POST"
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var input: [[String:Any]] = messages.suffix(20).map { ["role": $0.role, "content": $0.text] }
            if let attachment {
                guard let jpeg = attachment.jpegData(compressionQuality: 0.84) else { throw RequestFailure(message: "JPEG error") }
                input[input.count - 1]["content"] = [
                    ["type":"input_text","text":prompt],
                    ["type":"input_image","image_url":"data:image/jpeg;base64," + jpeg.base64EncodedString()]
                ]
            }
            var body: [String:Any] = ["model":model.rawValue, "store":false, "stream":true,
                                      "max_output_tokens":3000, "input":input]
            if model != .compact { body["reasoning"] = ["effort":"low"] }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let answer = try await performStream(request) { type, event in
                switch type {
                case "response.output_text.delta", "response.refusal.delta":
                    if let delta = event["delta"] as? String { self.streaming += delta }
                case "response.completed":
                    let response = event["response"] as? [String: Any]
                    let output = response?["output"] as? [[String: Any]] ?? []
                    let final = output.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                        .compactMap { $0["text"] as? String ?? $0["refusal"] as? String }
                        .joined(separator: "\n")
                    return final.isEmpty ? self.streaming : final
                default: break
                }
                return nil
            }
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                error = PhoneCopy.text("OpenAI returned no text", "OpenAI не вернул текст")
                return nil
            }
            let reply = Entry(role: "assistant", text: answer)
            if attachment != nil && photo === attachment { photo = nil }
            messages.append(reply)
            saveHistory()
            return reply
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    private func transcribe(_ audio: Data, key: String) async throws -> String {
        let boundary = UUID().uuidString
        let prefix = "--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\ngpt-4o-mini-transcribe\r\n"
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"request.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n"
        let streamField = "--\(boundary)\r\nContent-Disposition: form-data; name=\"stream\"\r\n\r\ntrue\r\n"
        var body = Data((streamField + prefix).utf8)
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let final = try await performStream(request) { type, event in
            if type == "transcript.text.delta", let delta = event["delta"] as? String { self.voicePreview += delta }
            if type == "transcript.text.done" { return event["text"] as? String ?? self.voicePreview }
            return nil
        }
        let text = final.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw RequestFailure(message: PhoneCopy.text("No speech detected", "Речь не распознана"))
        }
        return text
    }

    private func performStream(_ request: URLRequest,
                               event handler: (String, [String: Any]) -> String?) async throws -> String {
        var request = request
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var data = Data()
            for try await byte in bytes.prefix(8192) { data.append(byte) }
            let root = try? JSONSerialization.jsonObject(with: data) as? [String:Any]
            let issue = root?["error"] as? [String:Any]
            let code = issue?["code"] as? String ?? issue?["type"] as? String ?? "request_error"
            let guidance: String
            switch status {
            case 401: guidance = PhoneCopy.text("Check the iPhone API key", "Проверьте ключ на iPhone")
            case 403,404: guidance = PhoneCopy.text("Check model access", "Проверьте доступ к модели")
            case 429: guidance = code == "insufficient_quota" ? "OpenAI API · проверьте баланс" : "Повторите позже"
            default: guidance = issue?["param"] as? String ?? "OpenAI"
            }
            throw RequestFailure(message: "\(guidance) · HTTP \(status) · \(code)")
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let raw = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard raw != "[DONE]", let event = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            if ["error", "response.failed", "response.incomplete", "transcript.text.failed"].contains(type) { break }
            if let result = handler(type, event) { return result }
        }
        throw RequestFailure(message: PhoneCopy.text("OpenAI interrupted the stream. Try again.",
                                                       "Поток OpenAI прервался. Попробуйте ещё раз."))
    }

    private struct RequestFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func saveHistory() {
        if messages.count > 100 { messages.removeFirst(messages.count - 100) }
        if let data = try? JSONEncoder().encode(messages) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }
}

@MainActor
private final class PhoneSpeech: ObservableObject {
    private struct Reply: Codable {
        let text: String
        let id: String
        let voice: String
        var nextPhrase = 0
    }

    @Published private(set) var activeID: String?
    @Published var error: String?
    private let queueKey = "doppiko.phone.queued-speech"
    private var reply: Reply?
    private var foreground = false
    private var task: Task<Void, Never>?
    private var output: PhonePCMOutput?
    private var generation = UUID()
    private let cache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    init() {
        if let data = UserDefaults.standard.data(forKey: queueKey) {
            reply = try? JSONDecoder().decode(Reply.self, from: data)
        }
    }

    func setForeground(_ active: Bool, key: String?) {
        foreground = active
        if active { resume(key: key) }
        else {
            cancelPlayback()
            error = nil
        }
    }

    func stop() {
        reply = nil
        persist()
        error = nil
        cancelPlayback()
    }

    func enqueue(_ text: String, id: String, voice: String, key: String?) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if reply?.id != id {
            cancelPlayback()
            reply = Reply(text: text, id: id, voice: voice)
            persist()
        }
        resume(key: key)
    }

    private func persist() {
        UserDefaults.standard.set(reply.flatMap { try? JSONEncoder().encode($0) }, forKey: queueKey)
    }

    private func cancelPlayback() {
        generation = UUID()
        task?.cancel()
        task = nil
        activeID = nil
        output?.stop()
        output = nil
    }

    func resume(key: String?) {
        guard foreground, task == nil, let reply else { return }
        guard let key, !key.isEmpty else {
            error = PhoneCopy.text("Add your OpenAI key to listen on iPhone.", "Добавьте ключ OpenAI, чтобы слушать ответы на iPhone.")
            return
        }
        error = nil
        let token = UUID()
        generation = token
        activeID = reply.id
        task = Task {
            defer { if generation == token { cancelPlayback() } }
            do {
                let parts = Self.phrases(reply.text)
                let player = PhonePCMOutput()
                output = player
                for index in parts.indices.dropFirst(reply.nextPhrase) {
                    try Task.checkCancellation()
                    let phrase = parts[index]
                    let cacheKey = (reply.voice + "\n" + phrase) as NSString
                    if let hit = cache.object(forKey: cacheKey) {
                        try player.append(hit as Data)
                    } else {
                        let pcm = try await Self.generate(phrase, voice: reply.voice, key: key) { data in
                            try Task.checkCancellation()
                            try player.append(data)
                        }
                        cache.setObject(pcm as NSData, forKey: cacheKey, cost: pcm.count)
                    }
                    try player.flush { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.reply?.nextPhrase = index + 1
                        self.persist()
                    }
                }
                try await player.drained()
                guard generation == token else { return }
                self.reply = nil
                persist()
            } catch {
                guard generation == token, foreground, !Task.isCancelled else { return }
                self.error = (error as? VoiceError)?.message ?? PhoneCopy.text(
                    "OpenAI audio paused. Tap Retry to continue.", "Озвучка OpenAI остановилась. Нажмите «Повторить», чтобы продолжить.")
            }
        }
    }

    private nonisolated static func generate(_ text: String, voice: String, key: String,
                                             onAudio: @escaping @MainActor (Data) throws -> Void) async throws -> Data {
        let endpoint = URL(string: "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1-mini")!
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        let timeout = Task {
            try await Task.sleep(for: .seconds(45))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel(); socket.cancel(with: .normalClosure, reason: nil) }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            socket.resume()
            var audio = Data()
            var requested = false
            while true {
                try Task.checkCancellation()
                let bytes: Data
                switch try await socket.receive() {
                case .string(let string): bytes = Data(string.utf8)
                case .data(let data): bytes = data
                @unknown default: continue
                }
                guard let event = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let type = event["type"] as? String else { continue }
                switch type {
                case "session.created" where !requested:
                    let payload: [String: Any] = [
                        "type": "response.create",
                        "response": [
                            "conversation": "none",
                            "input": [["type": "message", "role": "user", "content": [["type": "input_text", "text": text]]]],
                            "output_modalities": ["audio"],
                            "max_output_tokens": min(2_048, max(384, text.count * 5)),
                            "instructions": "Read the input verbatim in its original language, in a natural, even voice. Read only the supplied text, without commentary, sound effects or music.",
                            "tools": [],
                            "audio": ["output": ["format": ["type": "audio/pcm", "rate": 24_000], "voice": voice]]
                        ]
                    ]
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    try await socket.send(.string(String(decoding: data, as: UTF8.self)))
                    requested = true
                case "response.output_audio.delta", "response.audio.delta":
                    guard let delta = event["delta"] as? String, let chunk = Data(base64Encoded: delta),
                          audio.count + chunk.count <= 2_400_000 else { throw VoiceError.unavailable }
                    audio.append(chunk)
                    try await onAudio(chunk)
                case "response.done":
                    guard let response = event["response"] as? [String: Any],
                          response["status"] as? String == "completed",
                          !audio.isEmpty, audio.count.isMultiple(of: 2) else { throw VoiceError.unavailable }
                    return audio
                case "error":
                    let detail = event["error"] as? [String: Any]
                    throw VoiceError.rejected(detail?["code"] as? String)
                default: break
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private static func phrases(_ text: String) -> [String] {
        var remaining = text[...]
        var result: [String] = []
        while remaining.count > 420 {
            let range = remaining.prefix(420)
            let minimum = range.index(range.startIndex, offsetBy: 210)
            let punctuation = range[minimum...].lastIndex(where: { ".!?。！？\n".contains($0) })
            let space = range[minimum...].lastIndex(where: \.isWhitespace)
            let end = (punctuation ?? space).map { range.index(after: $0) } ?? range.endIndex
            result.append(String(remaining[..<end]))
            remaining = remaining[end...]
        }
        if !remaining.isEmpty { result.append(String(remaining)) }
        return result
    }

    private enum VoiceError: Error {
        case unavailable
        case rejected(String?)
        var message: String {
            switch self {
            case .rejected("invalid_api_key"):
                return PhoneCopy.text("Check the OpenAI key in Settings.", "Проверьте ключ OpenAI в настройках.")
            case .rejected("insufficient_quota"), .rejected("rate_limit_exceeded"):
                return PhoneCopy.text("OpenAI voice is unavailable. Check your project balance or try again later.",
                                      "Озвучка OpenAI недоступна. Проверьте баланс проекта или попробуйте позже.")
            default:
                return PhoneCopy.text("OpenAI could not generate audio. Try again.", "OpenAI не удалось сгенерировать озвучку. Попробуйте ещё раз.")
            }
        }
    }
}

@MainActor
private final class PhonePCMOutput {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var bytes = Data()
    private var outstanding = 0
    private var started = false

    func append(_ data: Data) throws {
        bytes.append(data)
        if bytes.count >= 5_760 { try schedule() }
    }

    func flush(onPlayed: @escaping @MainActor () -> Void) throws {
        try schedule()
        // A silent end marker fires only after the preceding phrase is audible.
        bytes.append(contentsOf: [UInt8(0), UInt8(0)])
        try schedule(onPlayed: onPlayed)
    }

    private func schedule(onPlayed: (@MainActor () -> Void)? = nil) throws {
        let frames = bytes.count / 2
        guard frames > 0 else { return }
        if !started {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            do { try engine.start() }
            catch {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                throw error
            }
            started = true
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        bytes.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self)
            for index in 0..<frames {
                let sample = UInt16(base[index * 2]) | (UInt16(base[index * 2 + 1]) << 8)
                samples[index] = Float(Int16(bitPattern: sample)) / 32_768
            }
        }
        bytes.removeFirst(frames * 2)
        outstanding += 1
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                self.outstanding -= 1
                onPlayed?()
            }
        }
        if !node.isPlaying { node.play() }
    }

    func drained() async throws {
        while outstanding > 0 {
            guard node.isPlaying, engine.isRunning else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func stop() {
        guard started else { return }
        started = false
        node.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

@MainActor
private final class PhoneTaskActivityObserver: ObservableObject {
    private var activity: Activity<MacTaskActivity>?
    private var sawRunningTask = false
    private var backgroundTime = UIBackgroundTaskIdentifier.invalid

    func keepCompletionInBackground() {
        guard backgroundTime == .invalid else { return }
        backgroundTime = UIApplication.shared.beginBackgroundTask(withName: "Finish Mac task update") { [weak self] in
            Task { @MainActor in self?.endBackgroundTime() }
        }
    }

    func endBackgroundTime() {
        guard backgroundTime != .invalid else { return }
        let current = backgroundTime
        backgroundTime = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }

    func update(busy: Bool, canStart: Bool, notify: Bool, preview: UIImage?) {
        if busy {
            sawRunningTask = true
            guard canStart, activity == nil, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            activity = Activity<MacTaskActivity>.activities.first {
                $0.activityState == .active || $0.activityState == .stale
            }
            if activity == nil {
                activity = try? Activity.request(attributes: MacTaskActivity(startedAt: .now),
                                                 content: ActivityContent(state: .init(complete: false), staleDate: nil),
                                                 pushType: nil)
            }
        } else {
            let previous = activity ?? Activity<MacTaskActivity>.activities.first {
                $0.activityState == .active || $0.activityState == .stale
            }
            let shouldNotify = notify && sawRunningTask
            activity = nil
            sawRunningTask = false
            Task {
                defer { if !sawRunningTask { endBackgroundTime() } }
                if let previous {
                    await previous.end(ActivityContent(state: .init(complete: true), staleDate: nil),
                                       dismissalPolicy: .after(.now.addingTimeInterval(20)))
                }
                if shouldNotify {
                    let content = UNMutableNotificationContent()
                    content.title = "Doppiko"
                    content.body = PhoneCopy.text("Mac task ended. Open to see the result.", "Задача на Mac завершилась. Откройте результат.")
                    content.sound = .default
                    content.userInfo = ["destination": "mac"]
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    defer { try? FileManager.default.removeItem(at: directory) }
                    if let attachment = notificationArtwork(preview, directory: directory) {
                        content.attachments = [attachment]
                    }
                    try? await UNUserNotificationCenter.current().add(
                        UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
                }
            }
        }
    }

    private func notificationArtwork(_ preview: UIImage?, directory: URL) -> UNNotificationAttachment? {
        guard let source = preview ?? UIImage(named: "GlassFold") else { return nil }
        let width: CGFloat = preview == nil ? 480 : 720
        let height = width * max(1, source.size.height) / max(1, source.size.width)
        let size = CGSize(width: width, height: height)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor(PhoneTheme.canvas).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let rectangle = CGRect(origin: .zero, size: size)
            source.draw(in: preview == nil ? rectangle.insetBy(dx: width * 0.28, dy: height * 0.28) : rectangle)
        }
        do {
            let url = directory.appendingPathComponent("Doppiko.jpg")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try image.jpegData(compressionQuality: 0.74)?.write(to: url)
            return try UNNotificationAttachment(identifier: "doppiko", url: url)
        } catch { return nil }
    }

}


@MainActor
private final class PhoneNotifications: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate, ObservableObject {
    @Published var openMac = false

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.notification.request.content.userInfo["destination"] as? String == "mac" else { return }
        await MainActor.run { openMac = true }
    }
}
