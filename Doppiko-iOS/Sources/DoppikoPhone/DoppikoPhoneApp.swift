import SwiftUI
import Network
import UIKit
import AVFoundation
import Security
import NaturalLanguage

@main
struct DoppikoPhoneApp: App {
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
    @StateObject private var phoneChat = StandalonePhoneChat()
    @State private var speech = AVSpeechSynthesizer()
    @FocusState private var phoneFocused: Bool
    @State private var section: SectionTab = .chat
    @AppStorage("doppiko.phone.introduction.v1") private var introduced = false
    @State private var introPage = 0

    private enum SectionTab: Hashable { case chat, mac, settings }
    @State private var showHistory = false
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
                                        }
                                    }
                                    if useMacChat && link.paired {
                                        connectedContent.simultaneousGesture(TapGesture().onEnded { inputFocused = false })
                                        composer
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
                                            Label(PhoneCopy.text("History", "История"), systemImage: "clock")
                                        }
                                    }
                                }
                            }
                        }
                        .tabItem { Label(PhoneCopy.text("Chat", "Чат"), systemImage: "bubble.left") }.tag(SectionTab.chat)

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
                                Section(PhoneCopy.text("Assistant", "Ассистент")) {
                                    Toggle(PhoneCopy.text("Play Mac replies on Mac", "Озвучивать ответы на Mac"), isOn: $link.replyOnMac)
                                    Button { showsKeyEditor = true } label: {
                                        Label(PhoneCopy.text("OpenAI key on iPhone", "Ключ OpenAI на iPhone"), systemImage: "key")
                                    }
                                    if phoneChat.hasKey {
                                        Button(PhoneCopy.text("Remove iPhone key", "Удалить ключ с iPhone"), role: .destructive) { phoneChat.removeKey() }
                                    }
                                    Button(PhoneCopy.text("Show introduction", "Показать знакомство")) { introPage = 0; introduced = false }
                                }
                            }
                            .navigationTitle(PhoneCopy.text("Settings", "Настройки"))
                        }
                        .tabItem { Label(PhoneCopy.text("Settings", "Настройки"), systemImage: "slider.horizontal.3") }.tag(SectionTab.settings)
                    }
                    .tint(PhoneTheme.ink)
                } else {
                    introduction
                }
            }
            .foregroundStyle(PhoneTheme.ink)
            .onChange(of: section) { _, _ in inputFocused = false; updateScreenSubscription() }
            .onChange(of: introduced) { _, _ in updateScreenSubscription() }
            .fullScreenCover(isPresented: $fullScreen, onDismiss: updateScreenSubscription) {
                monitor(expanded: true)
            }
            .preferredColorScheme(.dark)
            .onChange(of: link.spokenReply?.id) { _, _ in
                if let reply = link.spokenReply { speakOnPhone(reply.text) }
            }
            .alert(PhoneCopy.text("OpenAI key", "Ключ OpenAI"), isPresented: $showsKeyEditor) {
                SecureField("sk-…", text: $keyDraft).textInputAutocapitalization(.never)
                Button(PhoneCopy.text("Cancel", "Отмена"), role: .cancel) { keyDraft = "" }
                Button(PhoneCopy.text("Save", "Сохранить")) { phoneChat.updateKey(keyDraft); keyDraft = "" }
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
            .task { link.start() }
            .onChange(of: scenePhase) { _, phase in link.setForeground(phase == .active) }

        }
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
                            Image(systemName: "bubble.left").foregroundStyle(.secondary)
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
        if !viewing { link.stopManual(); remoteKeyboard = false }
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
                PhoneScreenViewport(image: frame, controlling: link.manualActive) { kind, point, delta in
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
                .disabled(!link.connected || link.busy)
                Button { inputFocused = false; fullScreen.toggle() } label: {
                    Label(expanded ? PhoneCopy.text("Close full screen", "Выйти из полноэкранного режима") : PhoneCopy.text("Full screen", "Во весь экран"),
                          systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .labelStyle(.iconOnly).font(.system(size: 19, weight: .medium)).frame(width: 48, height: 48)
                        .background(.thinMaterial, in: Circle())
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 14).padding(.top, 4)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let code = link.manualCode {
                    VStack(spacing: 4) {
                        Text(code).font(.title2.monospacedDigit())
                        Text(PhoneCopy.text("Compare the code on your Mac, then approve there.", "Сравните код и подтвердите на Mac."))
                            .font(.caption)
                    }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if let error = link.manualError, !link.manualActive {
                    Text(error).font(.caption).multilineTextAlignment(.center)
                        .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
                if link.manualActive && remoteKeyboard { macKeyboard }
                else { composer }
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
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if phoneChat.messages.isEmpty {
                            VStack(alignment: .leading, spacing: 16) {
                                mark(48)
                                Text(PhoneCopy.text("How can I help?", "Чем помочь?"))
                                    .font(.system(.largeTitle, design: .serif))
                                if !phoneChat.hasKey {
                                    Button { showsKeyEditor = true } label: {
                                        Label(PhoneCopy.text("Add OpenAI key", "Добавить ключ OpenAI"), systemImage: "key")
                                    }.buttonStyle(.bordered)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 38)
                        }
                        ForEach(phoneChat.messages) { message in
                            messageBubble(message.role, message.text).id(message.id)
                        }
                        if phoneChat.busy {
                            ShiningLabel(title: PhoneCopy.text("Thinking…", "Думаю…")).font(.footnote)
                                .id("phone-thinking")
                        }
                        if let error = phoneChat.error {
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
            }
            HStack(spacing: 10) {
                TextField(PhoneCopy.text("Ask Doppiko…", "Напишите задачу…"), text: $phoneDraft, axis: .vertical)
                    .lineLimit(1...5).focused($phoneFocused)
                Button {
                    guard phoneChat.hasKey else { showsKeyEditor = true; return }
                    let text = phoneDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    phoneDraft = ""
                    phoneFocused = false
                    Task { await phoneChat.send(text) }
                } label: {
                    Label(PhoneCopy.text("Send message", "Отправить сообщение"), systemImage: "arrow.up")
                        .labelStyle(.iconOnly).frame(width: 42, height: 42)
                }.buttonStyle(.bordered).disabled(phoneChat.busy || phoneDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(10).background(PhoneTheme.card, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 14).padding(.bottom, 8)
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

    private var connectedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Circle().fill(link.busy ? Color.orange : Color.green).frame(width: 6, height: 6)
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
                        if !link.messages.contains(where: { $0.role == "user" }) && link.streaming.isEmpty {
                            VStack(alignment: .leading, spacing: 18) {
                                mark(66)
                                Text(PhoneCopy.text("How can I help?", "Чем помочь?"))
                                    .font(.system(size: 38, weight: .regular, design: .serif)).tracking(-1)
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
                            messageBubble(message.role, message.text).id(message.id)
                        }
                        if !link.streaming.isEmpty { messageBubble("assistant", link.streaming).id("streaming-message") }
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

    private func messageBubble(_ role: String, _ text: String) -> some View {
        HStack {
            if role == "user" { Spacer(minLength: 35) }
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(.system(size: 15)).foregroundStyle(PhoneTheme.ink).lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .background(role == "user" ? .white.opacity(0.12) : .clear,
                                in: RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 4) {
                    Button { UIPasteboard.general.string = text } label: {
                        Label(PhoneCopy.text("Copy", "Копировать"), systemImage: "doc.on.doc")
                            .labelStyle(.iconOnly).frame(width: 40, height: 34)
                    }
                    if role != "user" {
                        Button { playMessage(text) } label: {
                            Label(PhoneCopy.text("Read aloud", "Озвучить"), systemImage: "speaker.wave.2")
                                .labelStyle(.iconOnly).frame(width: 40, height: 34)
                        }
                    }
                }.buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            if role != "user" { Spacer(minLength: 28) }
        }
    }

    private func playMessage(_ text: String) {
        if speech.isSpeaking {
            speech.stopSpeaking(at: .immediate)
            return
        }
        speakOnPhone(text)
    }

    private func speakOnPhone(_ text: String) {
        speech.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        if let language = NLLanguageRecognizer.dominantLanguage(for: text) {
            utterance.voice = AVSpeechSynthesisVoice(language: language.rawValue)
        }
        speech.speak(utterance)
    }

    private var composer: some View {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = inputFocused || !text.isEmpty || link.listening
        let symbol = link.listening || link.busy ? "stop.fill" : text.isEmpty ? "mic" : "arrow.up"
        let label = link.listening ? PhoneCopy.text("Send recording", "Отправить запись")
            : link.busy ? PhoneCopy.text("Stop task", "Остановить задачу")
            : text.isEmpty ? PhoneCopy.text("Start recording", "Начать запись")
            : PhoneCopy.text("Send message", "Отправить сообщение")

        return VStack(alignment: .leading, spacing: 0) {
            if !link.transcriptPreview.isEmpty {
                Text(link.transcriptPreview).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).padding(.horizontal, 16).padding(.top, 8)
            }
            HStack(alignment: .bottom, spacing: 8) {
                if link.listening {
                    HStack(spacing: 4) {
                        ForEach(Array([0.45, 0.72, 1.0, 0.72, 0.45].enumerated()), id: \.offset) { _, weight in
                            Capsule().fill(PhoneTheme.accent)
                                .frame(width: 3, height: 5 + link.microphoneLevel * weight * 20)
                        }
                    }
                    .frame(height: 40)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: link.microphoneLevel)
                    .accessibilityLabel(PhoneCopy.text("Microphone active", "Микрофон включён"))
                } else {
                    composerField
                        .lineLimit(expanded ? 3...7 : 1...1)
                        .padding(.vertical, expanded ? 10 : 12)
                }
                Spacer(minLength: 0)
                if !text.isEmpty && !link.listening && !link.busy {
                    Button {
                        inputFocused = false
                        Task { await link.toggleListening() }
                    } label: {
                        Label(PhoneCopy.text("Record voice", "Записать голос"), systemImage: "mic")
                            .labelStyle(.iconOnly).frame(width: 38, height: 44)
                    }.buttonStyle(.plain).disabled(!link.connected || link.sending)
                }
                Button {
                    Task {
                        inputFocused = false
                        if link.listening { await link.toggleListening() }
                        else if link.busy { await link.stopTask() }
                        else if text.isEmpty { await link.toggleListening() }
                        else if await link.send(text), request.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                            request = ""
                            inputFocused = false
                        }
                    }
                } label: {
                    Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 32, height: 32)
                        .foregroundStyle(.black)
                        .background(PhoneTheme.ink, in: RoundedRectangle(cornerRadius: 3))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!link.connected || link.sending)
                .accessibilityLabel(label)
            }
            .padding(.leading, 16).padding(.trailing, 3).padding(.vertical, 2)
        }
        .background(PhoneTheme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(inputFocused ? PhoneTheme.accent : .white.opacity(0.14))
                .allowsHitTesting(false)
        }
        .frame(maxWidth: 560)
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.78), value: expanded)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    private var composerField: some View {
        TextField(PhoneCopy.text("Ask Doppiko…", "Напишите задачу…"), text: $request, axis: .vertical)
            .font(.system(size: 14)).textFieldStyle(.plain)
            .focused($inputFocused)
            .disabled(link.listening || link.busy || link.sending || !link.connected)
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
                Text(PhoneCopy.text("Use the address shown in Mac settings.", "Введите адрес из настроек на Mac."))
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("192.168.1.10:12345", text: $macAddress)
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
        let parts = macAddress.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let ip = IPv4Address(String(parts[0])),
              let number = UInt16(parts[1]), number > 0,
              let port = NWEndpoint.Port(rawValue: number) else { return nil }
        return .hostPort(host: .ipv4(ip), port: port)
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
}

private struct AdaptiveGlassSurface<S: Shape>: ViewModifier {
    let shape: S

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content.background(.white.opacity(0.065), in: shape)
        }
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
        if #available(iOS 26, *) {
            configuration.label.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            configuration.label.background(.thinMaterial, in: Capsule())
                .opacity(configuration.isPressed ? 0.76 : 1)
        }
    }

    private func resisted(_ amount: CGFloat) -> CGFloat {
        max(-16, min(16, amount * 0.22))
    }
}

private struct PhoneScreenViewport: UIViewRepresentable {
    let image: UIImage
    var controlling: Bool
    var event: (String, CGPoint, Double) -> Void

    final class Canvas: UIScrollView, UIScrollViewDelegate {
        let frameView = UIImageView()
        var event: ((String, CGPoint, Double) -> Void)?
        private let cursor = UIImageView(image: UIImage(systemName: "location.north.fill"))
        private var cursorPoint: CGPoint?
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
            cursor.tintColor = UIColor(red: 0.65, green: 0.73, blue: 1, alpha: 1)
            cursor.bounds.size = CGSize(width: 26, height: 26)
            cursor.transform = CGAffineTransform(rotationAngle: -.pi / 4)
            cursor.layer.shadowColor = UIColor.black.cgColor
            cursor.layer.shadowOpacity = 0.9
            cursor.layer.shadowRadius = 3
            cursor.isUserInteractionEnabled = false
            cursor.isHidden = true
            addSubview(cursor)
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
            cursor.isHidden = !enabled || cursorPoint == nil
            updateCursor()
        }

        private var imageRect: CGRect {
            guard let image = frameView.image else { return .zero }
            return AVMakeRect(aspectRatio: image.size, insideRect: frameView.bounds)
        }

        private func updateCursor() {
            guard let point = cursorPoint else { return }
            let rect = imageRect
            let position = CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
            cursor.center = frameView.convert(position, to: self)
            bringSubviewToFront(cursor)
        }

        private func send(_ kind: String, at location: CGPoint, clamp: Bool = false, delta: Double = 0) {
            let rect = imageRect
            guard rect.width > 0, rect.height > 0, clamp || rect.contains(location) else { return }
            let point = CGPoint(x: min(1, max(0, (location.x - rect.minX) / rect.width)),
                                y: min(1, max(0, (location.y - rect.minY) / rect.height)))
            cursorPoint = point
            cursor.isHidden = false
            updateCursor()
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
            updateCursor()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { frameView }
    }

    func makeUIView(context: Context) -> Canvas { Canvas() }
    func updateUIView(_ view: Canvas, context: Context) {
        view.frameView.image = image
        view.event = event
        view.setControlling(controlling)
    }
}

@MainActor
private final class StandalonePhoneChat: ObservableObject {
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

    private static func apiKey() -> String? {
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

    func send(_ text: String) async {
        guard !busy, let key = Self.apiKey() else { return }
        busy = true
        error = nil
        defer { busy = false }
        messages.append(Entry(role: "user", text: text))
        saveHistory()
        do {
            var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!, timeoutInterval: 45)
            request.httpMethod = "POST"
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": "gpt-5-mini",
                "store": false,
                "reasoning": ["effort": "minimal"],
                "max_output_tokens": 1000,
                "input": messages.suffix(20).map { ["role": $0.role, "content": $0.text] }
            ])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                error = PhoneCopy.text("OpenAI request failed", "Ошибка запроса OpenAI") + " (\(status))"
                return
            }
            let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let output = body?["output"] as? [[String: Any]] ?? []
            let answer = output.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                .compactMap { $0["text"] as? String ?? $0["refusal"] as? String }
                .joined(separator: "\n")
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                error = PhoneCopy.text("OpenAI returned no text", "OpenAI не вернул текст")
                return
            }
            messages.append(Entry(role: "assistant", text: answer))
            saveHistory()
        } catch {
            self.error = PhoneCopy.text("Unable to connect to OpenAI", "Не удалось подключиться к OpenAI")
        }
    }

    private func saveHistory() {
        if messages.count > 100 { messages.removeFirst(messages.count - 100) }
        if let data = try? JSONEncoder().encode(messages) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }
}
