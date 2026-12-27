import SwiftUI
import Network
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import Security
import NaturalLanguage

@main
struct DoppikoPhoneApp: App {
    var body: some Scene { WindowGroup { PhoneRoot() } }
}

@MainActor
private struct PhoneRoot: View {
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

    var body: some View {
            Group {
                if introduced {
                    switch section {
                    case .chat: home
                    case .mac: macPanel
                    case .settings: preferences
                    }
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
            .tint(PhoneTheme.ink)
            .preferredColorScheme(theme == 0 ? nil : (theme == 1 ? .light : .dark))
            .onChange(of: link.spokenReply?.id) { _, _ in
                if let reply = link.spokenReply { speakOnPhone(reply.text) }
            }
            .alert(PhoneCopy.text("OpenAI key", "Ключ OpenAI"), isPresented: $showsKeyEditor) {
                SecureField("sk-…", text: $keyDraft).textInputAutocapitalization(.never)
                Button(PhoneCopy.text("Cancel", "Отмена"), role: .cancel) { keyDraft = "" }
                Button(PhoneCopy.text("Save", "Сохранить")) { phoneChat.updateKey(keyDraft); keyDraft = "" }
            } message: {
                Text(PhoneCopy.text("Your key stays in Keychain. Messages, attachments and voice recordings in iPhone mode go to the OpenAI API. API charges may apply.", "Ключ хранится в связке ключей. В режиме iPhone сообщения, вложения и записи голоса отправляются в API OpenAI. Возможна плата за запросы."))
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
            .onChange(of: scenePhase) { _, phase in
                link.setForeground(phase == .active)
                if phase == .background && phoneChat.recording { phoneChat.cancelAudio(); voice = false }
            }
            .onChange(of: section) { _, value in
                if value != .chat && phoneChat.recording { phoneChat.cancelAudio(); voice = false }
            }

    }

    private var macPanel: some View {
        NavigationStack {
            Group {
                if link.paired {
                    monitor(expanded: false)
                        .navigationTitle(link.connectedName)
                        .navigationBarTitleDisplayMode(.inline)
                } else {
                    pairingContent
                        .background(PhoneTheme.canvas.ignoresSafeArea())
                        .navigationTitle("Mac")
                }
            }
            .toolbar { ToolbarItem(placement: .topBarLeading) { backButton } }
        }
    }

    private var preferences: some View {
        NavigationStack {
            List {
                Section {
                    Picker(PhoneCopy.text("Appearance", "Оформление"), selection: $theme) {
                        Text(PhoneCopy.text("System", "Системное")).tag(0)
                        Text(PhoneCopy.text("Light", "Светлое")).tag(1)
                        Text(PhoneCopy.text("Dark", "Тёмное")).tag(2)
                    }
                }
                Section(PhoneCopy.text("Connection", "Подключение")) {
                    LabeledContent("Mac", value: link.connected ? link.connectedName : PhoneCopy.text("Offline", "Не в сети"))
                    if link.paired {
                        Button(PhoneCopy.text("Disconnect", "Отключить"), role: .destructive) { link.disconnect() }
                    }
                }
                Section {
                    TextField(PhoneCopy.text("How should Doppiko respond?", "Как Doppiko должен отвечать?"), text:$instructions, axis:.vertical)
                        .lineLimit(2...8)
                } header: { Text(PhoneCopy.text("Custom instructions","Пользовательские инструкции")) }
                  footer: { Text(PhoneCopy.text("Sent with each regular iPhone chat request.", "Отправляются с каждым запросом в обычных чатах iPhone.")) }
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
            .toolbar { ToolbarItem(placement: .topBarLeading) { backButton } }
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
                       PhoneCopy.text("Open Mac from the menu to see its screen. Pinch to zoom.", "Выберите Mac в меню и сведите или разведите пальцы для масштаба.")]
        let glyphs = ["bubble.left.and.bubble.right", "waveform", "display"]
        return VStack(spacing: 24) {
            Spacer()
            mark(70)
            Image(systemName: glyphs[introPage]).font(.system(size: 28, weight: .light))
                .foregroundStyle(PhoneTheme.accent).accessibilityHidden(true)
            VStack(spacing: 12) {
                Text(titles[introPage]).font(.system(.largeTitle, design: .default)).accessibilityAddTraits(.isHeader)
                Text(details[introPage]).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .contentTransition(.opacity)
            Spacer()
            HStack(spacing: 6) {
                ForEach(0..<3) { index in
                    Capsule().fill(index == introPage ? PhoneTheme.accent : Color.primary.opacity(0.2))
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

    @AppStorage("doppiko.instructions") private var instructions = ""
    @AppStorage("doppiko.theme") private var theme = 0
    @State private var drawer = false
    @State private var search = ""
    @State private var renameID: UUID?
    @State private var newTitle = ""
    @State private var deleteID: UUID?
    @State private var photo: PhotosPickerItem?
    @State private var picking = false
    @State private var importing = false
    @State private var attachment: Data?
    @State private var fileText = ""
    @State private var fileName = ""
    @State private var voice = false
    @State private var readingReply = false
    @State private var job: Task<Void, Never>?
    @State private var searchWeb = false
    @State private var draw = false
    @State private var copied = ""
    @State private var attachmentError = ""
    @State private var loading = false
    private var motion: Animation? { reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.08) }
    private var macMode: Bool { useMacChat && link.paired }
    private var backButton: some View {
        Button { section = .chat } label: { Label(PhoneCopy.text("Chat", "Чат"), systemImage: "chevron.left") }
    }
    private func slide(_ open: Bool) {
        phoneFocused = false
        inputFocused = false
        withAnimation(motion) { drawer = open }
        if !open { search = "" }
    }
    private func clearDraft() {
        phoneDraft = ""
        attachment = nil
        fileName = ""
        fileText = ""
        attachmentError = ""
        searchWeb = false
        draw = false
    }
    private func fresh() {
        if macMode { selectChat(nil) }
        else { phoneChat.open(nil); clearDraft() }
        slide(false)
    }
    private var locked: Bool { phoneChat.busy || phoneChat.recording || loading }
    private var home: some View {
        GeometryReader { geo in
            let width = min(344, geo.size.width * 0.85)
            ZStack(alignment: .leading) {
                if drawer {
                    sidebar.frame(width: width).transition(.move(edge: .leading))
                }
                VStack(spacing: 0) {
                    header
                    if macMode {
                        connectedContent.simultaneousGesture(TapGesture().onEnded { inputFocused = false })
                        composer
                    } else { standaloneChat }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PhoneTheme.canvas.ignoresSafeArea())
                .accessibilityHidden(drawer)
                .overlay {
                    if drawer {
                        Color.black.opacity(0.28).ignoresSafeArea().onTapGesture { slide(false) }
                    }
                }
                .offset(x: drawer ? width : 0)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { g in
                guard abs(g.translation.height) < abs(g.translation.width) else { return }
                if phoneChat.recording { return }
                if drawer && g.translation.width < -45 { slide(false) }
                else if g.startLocation.x < 32 && g.translation.width > 52 { slide(true) }
            })
        }
        .background(PhoneTheme.card.ignoresSafeArea())
        .alert(PhoneCopy.text("Rename chat","Переименовать чат"), isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })) {
            TextField(PhoneCopy.text("Name","Название"), text: $newTitle)
            Button(PhoneCopy.text("Save","Сохранить")) { phoneChat.rename(renameID, newTitle) }
            Button(PhoneCopy.text("Cancel","Отмена"),role: .cancel) {}
        }
        .confirmationDialog(PhoneCopy.text("Delete chat?","Удалить чат?"), isPresented: Binding(get: { deleteID != nil },set: { if !$0 { deleteID = nil } }),titleVisibility: .visible) {
            Button(PhoneCopy.text("Delete","Удалить"),role: .destructive) { phoneChat.delete(deleteID) }
        }
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Doppiko").font(.title2.bold())
                Spacer()
                Button { slide(false) } label: { Image(systemName:"xmark").frame(width:44,height:44) }.accessibilityLabel(PhoneCopy.text("Close","Закрыть"))
            }
            HStack {
                Image(systemName:"magnifyingglass")
                TextField(PhoneCopy.text("Search chats","Поиск по чатам"),text:$search)
            }.padding(12).background(PhoneTheme.canvas,in:Capsule())
            Button { useMacChat = false; phoneChat.open(nil); clearDraft(); slide(false) } label: {
                Label(PhoneCopy.text("New chat","Новый чат"),systemImage:"square.and.pencil")
            }.disabled(locked)
            Button { slide(false); section = .mac } label: { Label(PhoneCopy.text("Mac screen","Экран Mac"),systemImage:"display") }
            if link.paired {
                Button { useMacChat = true; slide(false); showHistory = true } label: {
                    Label(PhoneCopy.text("Mac chats","Чаты Mac"),systemImage:"bubble.left.and.bubble.right")
                }
            }
            Divider()
            Text(PhoneCopy.text("On iPhone","На iPhone")).font(.caption.bold()).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(phoneChat.filtered(search)) { chat in
                        Button {
                            useMacChat = false
                            phoneChat.open(chat.id)
                            clearDraft()
                            slide(false)
                        } label: {
                            HStack {
                                if chat.pinned == true { Image(systemName:"pin.fill").font(.caption) }
                                Text(chat.title).lineLimit(1)
                            }.padding(.horizontal,10)
                                .frame(maxWidth:.infinity,minHeight:46,alignment:.leading)
                                .background(chat.id == phoneChat.current && !macMode ? PhoneTheme.canvas : .clear,in:RoundedRectangle(cornerRadius:14))
                        }
                        .contextMenu {
                            Button { phoneChat.pin(chat.id) } label: {
                                Label(chat.pinned == true ? PhoneCopy.text("Unpin","Открепить") : PhoneCopy.text("Pin","Закрепить"),systemImage:chat.pinned == true ? "pin.slash" : "pin")
                            }
                            Button { newTitle = chat.title; renameID = chat.id } label: { Label(PhoneCopy.text("Rename","Переименовать"),systemImage:"pencil") }
                            Button(role:.destructive) { deleteID = chat.id } label: { Label(PhoneCopy.text("Delete","Удалить"),systemImage:"trash") }
                        }
                    }
                }.disabled(locked)
            }.scrollDismissesKeyboard(.interactively)
            Divider()
            Button { slide(false); section = .settings } label: {
                HStack { mark(30); Text(PhoneCopy.text("Settings","Настройки")); Spacer(); Image(systemName:"ellipsis") }.frame(height:46)
            }
        }.padding(.horizontal,18).buttonStyle(.plain)
    }
    private var header: some View {
        HStack {
            Button { slide(true) } label: {
                VStack(alignment:.leading,spacing:5) {
                    Capsule().frame(width:19,height:2)
                    Capsule().frame(width:12,height:2)
                }.frame(width:44,height:44).contentShape(Circle())
            }.accessibilityLabel(PhoneCopy.text("Menu","Меню")).background(.regularMaterial,in:Circle()).shadow(color:.black.opacity(0.10),radius:9,y:3)
            if macMode { Text("Mac").font(.headline) }
            else if phoneChat.temporary {
                Label(PhoneCopy.text("Temporary","Временный"),systemImage:"bubble.left.and.exclamationmark.bubble.right").font(.subheadline).lineLimit(1)
            }
            Spacer()
            HStack(spacing:0) {
                Button(action:fresh) { Image(systemName:"square.and.pencil").frame(width:44,height:44) }
                    .accessibilityLabel(PhoneCopy.text("New chat","Новый чат"))
                    .disabled(locked || (macMode && (!link.supportsHistory || link.busy || link.listening || link.sending)))
                Menu {
                    Button { useMacChat = false } label: { Label("iPhone",systemImage: macMode ? "iphone" : "checkmark") }
                    Button { if link.paired { useMacChat = true } else { section = .mac } } label: { Label("Mac",systemImage:macMode ? "checkmark" : "desktopcomputer") }
                    if !macMode {
                        Button {
                            phoneChat.open(nil,temporary:!phoneChat.temporary)
                            clearDraft()
                        } label: {
                            Label(phoneChat.temporary ? PhoneCopy.text("Leave temporary chat","Закрыть временный чат") : PhoneCopy.text("Temporary chat","Временный чат"),systemImage:"bubble.left")
                        }.disabled(locked)
                    }
                    if !macMode && !phoneChat.messages.isEmpty {
                        ShareLink(item:phoneChat.messages.map { ($0.role == "user" ? "› " : "Doppiko · ") + $0.text }.joined(separator:"\n\n"))
                    }
                    Button { section = .settings } label: { Label(PhoneCopy.text("Settings","Настройки"),systemImage:"gearshape") }
                } label: { Image(systemName:"ellipsis").frame(width:44,height:44) }.accessibilityLabel(PhoneCopy.text("More","Ещё"))
            }.background(.regularMaterial,in:Capsule()).shadow(color:.black.opacity(0.1),radius:10,y:3)
        }.disabled(phoneChat.recording).font(.system(size:19,weight:.medium)).buttonStyle(.plain).padding(.horizontal,16).padding(.vertical,6)
    }
    private var standaloneChat: some View {
        VStack(spacing:0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:21) {
                        ForEach(phoneChat.messages) { message in
                            VStack(alignment:message.role == "user" ? .trailing : .leading,spacing:8) {
                                if let data = phoneChat.image(message.id), let photo = UIImage(data:data) {
                                    Image(uiImage:photo).resizable().scaledToFit().frame(maxWidth:280,maxHeight:340).clipShape(RoundedRectangle(cornerRadius:20))
                                    ShareLink(item:Image(uiImage:photo),preview:SharePreview("Doppiko",image:Image(uiImage:photo)))
                                }
                                messageBubble(message.role,message.text)
                            }.frame(maxWidth:.infinity,alignment:message.role == "user" ? .trailing : .leading)
                            .id(message.id).transition(.opacity.combined(with:.move(edge:.bottom)))
                        }
                        if phoneChat.busy {
                            if phoneChat.partial.isEmpty { ShiningLabel(title:phoneChat.progress).font(.callout) }
                            else { Text(phoneChat.partial).lineSpacing(4).textSelection(.enabled) }
                        }
                        if let error = phoneChat.error { Text(error).font(.callout).foregroundStyle(.secondary) }
                        Color.clear.frame(height:1).id("end")
                    }.padding(.horizontal,18).padding(.top,16)
                }.scrollDismissesKeyboard(.interactively)
                .overlay {
                    if phoneChat.messages.isEmpty && !phoneChat.busy && phoneChat.error == nil && !phoneFocused {
                        VStack(spacing:16) {
                            Text(PhoneCopy.text("What can I help with?", "Чем могу помочь?")).font(.title2.weight(.semibold))
                            if phoneChat.temporary {
                                Text(PhoneCopy.text("This chat stays out of local history. Requests still go to OpenAI.", "Этот чат не попадёт в историю на iPhone. Запросы отправляются в OpenAI."))
                                    .multilineTextAlignment(.center).foregroundStyle(.secondary).font(.callout).padding(.horizontal,34)
                            }
                            if !phoneChat.hasKey {
                                Button { showsKeyEditor = true } label: { Label(PhoneCopy.text("Add OpenAI API key","Добавить API-ключ OpenAI"),systemImage:"key") }.font(.subheadline).foregroundStyle(.secondary)
                            }
                        }.transition(.opacity)
                    }
                }
                .simultaneousGesture(TapGesture().onEnded { phoneFocused = false })
                .onChange(of:phoneChat.messages.last?.id,initial:true) { _,_ in proxy.scrollTo("end",anchor:.bottom) }
                .onChange(of:phoneChat.partial.count / 100) { _,_ in proxy.scrollTo("end",anchor:.bottom) }
                .onChange(of:phoneChat.busy) { _,_ in proxy.scrollTo("end",anchor:.bottom) }
                .animation(motion,value:phoneChat.messages.count)
            }
            entryBar
        }
    }
    private var draft: String { phoneDraft.trimmingCharacters(in:.whitespacesAndNewlines) }
    private func submit() {
        guard phoneChat.hasKey else { showsKeyEditor = true; return }
        guard !locked, !draft.isEmpty else { return }
        let text = draft, image = attachment, document = fileText, web = searchWeb, generate = draw
        clearDraft()
        phoneFocused = false
        job = Task { await phoneChat.send(text, photo:image, document:document, web:web, draw:generate) }
    }
    private func record(_ talk: Bool) {
        guard phoneChat.hasKey else { showsKeyEditor = true; return }
        if phoneChat.recording {
            job = Task {
                if let text = await phoneChat.transcribe() {
                    phoneDraft += (phoneDraft.isEmpty ? "" : " ") + text
                    if voice { readingReply = true; submit() }
                }
                voice = false
            }
        } else {
            voice = talk
            phoneFocused = false
            speech.stopSpeaking(at:.immediate)
            job = Task { await phoneChat.listen() }
        }
    }
    private var toolsMenu: some View {
        Menu {
            Button { picking = true } label: { Label(PhoneCopy.text("Photos","Фото"),systemImage:"photo") }
            Button { importing = true } label: { Label(PhoneCopy.text("Text file","Текстовый файл"),systemImage:"doc") }
            Button { draw.toggle(); searchWeb = false; phoneFocused = true } label: { Label(PhoneCopy.text("Create image","Создать изображение"),systemImage:"photo.on.rectangle") }
            Button { searchWeb.toggle(); draw = false; phoneFocused = true } label: { Label(PhoneCopy.text("Search the web","Поиск в интернете"),systemImage:"globe") }
        } label: { Image(systemName:"plus").frame(width:42,height:44) }
        .accessibilityLabel(PhoneCopy.text("Tools","Инструменты")).disabled(locked)
    }
    private var entryBar: some View {
        VStack(spacing:6) {
            if !attachmentError.isEmpty { Text(attachmentError).font(.caption) }
            if loading { ProgressView() }
            if phoneChat.recording {
                ZStack {
                    Circle().fill(LinearGradient(colors:[.indigo,.blue,.white],startPoint:.top,endPoint:.bottom)).blur(radius:3)
                    Image(systemName:"waveform").symbolEffect(.variableColor.iterative,options:.repeating,isActive:!reduceMotion).foregroundStyle(.white)
                }.frame(width:66,height:66).padding(12).transition(.scale.combined(with:.opacity))
            }
            VStack(alignment:.leading,spacing:0) {
                if attachment != nil || !fileName.isEmpty || draw || searchWeb {
                    HStack {
                        if let data = attachment, let img = UIImage(data:data) {
                            Image(uiImage:img).resizable().scaledToFill().frame(width:56,height:56).clipShape(RoundedRectangle(cornerRadius:12))
                        }
                        Text(fileName).lineLimit(1)
                        if draw { Text(PhoneCopy.text("Create image","Создать изображение")) }
                        if searchWeb { Text(PhoneCopy.text("Web search","Веб-поиск")) }
                        Spacer()
                        Button { attachment = nil; fileName = ""; fileText = ""; draw = false; searchWeb = false } label: { Image(systemName:"xmark.circle.fill").frame(width:34,height:34) }.accessibilityLabel(PhoneCopy.text("Remove","Убрать"))
                    }.font(.footnote).foregroundStyle(.secondary).padding(.horizontal,14).padding(.top,10)
                }
                HStack(alignment:.bottom,spacing:2) {
                    if phoneChat.recording {
                        Button { phoneChat.cancelAudio(); voice = false } label: { Image(systemName:"xmark").frame(width:44,height:44) }.accessibilityLabel(PhoneCopy.text("Cancel","Отмена"))
                        Text(phoneChat.reachedLimit ? PhoneCopy.text("Recording ready","Запись готова") : PhoneCopy.text("Listening…","Слушаю…")).frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                    } else {
                        toolsMenu
                        TextField(PhoneCopy.text("Ask Doppiko","Спросите Doppiko"),text:$phoneDraft,axis:.vertical)
                            .lineLimit(1...6).focused($phoneFocused).padding(.vertical,11)
                        if draft.isEmpty && !locked {
                            Button { record(false) } label: { Image(systemName:"mic").frame(width:36,height:44) }.accessibilityLabel(PhoneCopy.text("Dictate","Диктовать"))
                        }
                    }
                    Button {
                        if phoneChat.busy { job?.cancel(); voice = false; readingReply = false }
                        else if phoneChat.recording || draft.isEmpty { record(true) }
                        else { submit() }
                    } label: {
                        Image(systemName:phoneChat.busy ? "stop.fill" : phoneChat.recording ? "checkmark" : draft.isEmpty ? "waveform" : "arrow.up")
                            .font(.system(size:19,weight:.semibold)).foregroundStyle(.white)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width:36,height:36).background(Color.blue,in:Circle()).frame(width:44,height:44)
                    }.disabled(loading)
                    .accessibilityLabel(phoneChat.busy ? PhoneCopy.text("Stop","Стоп") : phoneChat.recording ? PhoneCopy.text("Finish","Готово") : draft.isEmpty ? PhoneCopy.text("Voice chat","Голосовой чат") : PhoneCopy.text("Send","Отправить"))
                }.padding(4)
            }.buttonStyle(.plain).background(.regularMaterial,in:RoundedRectangle(cornerRadius:27))
            .overlay(RoundedRectangle(cornerRadius:27).stroke(.secondary.opacity(0.12),lineWidth:0.5))
            .shadow(color:.black.opacity(0.13),radius:13,y:3)
        }.padding(.horizontal,16).padding(.bottom,10)
        .animation(motion,value:phoneChat.recording)
        .onChange(of:phoneChat.messages.last?.id) { _,_ in
            if readingReply, let last = phoneChat.messages.last, last.role == "assistant" {
                readingReply = false
                speakOnPhone(last.text)
            }
        }
        .onChange(of:phoneChat.error) { _,error in if error != nil { readingReply = false } }
        .photosPicker(isPresented:$picking,selection:$photo,matching:.images)
        .onChange(of:photo) { _,item in
            guard let item else { return }
            loading = true
            Task {
                defer { loading = false; photo = nil }
                if let data = try? await item.loadTransferable(type:Data.self), let image = UIImage(data:data) {
                    let scale = min(1,1536/max(image.size.width,image.size.height))
                    let size = CGSize(width:image.size.width*scale,height:image.size.height*scale)
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    attachment = UIGraphicsImageRenderer(size:size,format:format).image { _ in image.draw(in:CGRect(origin:.zero,size:size)) }.jpegData(compressionQuality:0.85)
                    attachmentError = ""
                } else { attachmentError = PhoneCopy.text("Could not load photo","Не удалось загрузить фото") }
            }
        }
        .fileImporter(isPresented:$importing,allowedContentTypes:[.plainText,.json,.commaSeparatedText]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
                guard size <= 100000 else { throw CocoaError(.fileReadTooLarge) }
                fileText = try String(contentsOf:url,encoding:.utf8)
                fileName = url.lastPathComponent
                attachmentError = ""
            } catch { attachmentError = PhoneCopy.text("Choose a UTF-8 file up to 100 KB","Выберите файл UTF-8 до 100 КБ") }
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
                    .foregroundStyle(Color.primary.opacity(0.76)).lineLimit(3)
                Spacer(minLength: 4)
                if link.busy {
                    Button { Task { await link.stopTask() } } label: {
                        Label(PhoneCopy.text("Stop", "Стоп"), systemImage: "stop.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.84))
                            .padding(.horizontal, 11).padding(.vertical, 7)
                            .background(Color.primary.opacity(0.08), in: Capsule())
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
                                    .font(.system(size: 38, weight: .regular, design: .default)).tracking(-1)
                                ForEach([PhoneCopy.text("Explain my screen", "Объясни экран"),
                                         PhoneCopy.text("Compare two items", "Сравни два объекта"),
                                         PhoneCopy.text("Help me draw", "Помоги с рисунком")], id: \.self) { title in
                                    Button(title) { request = title }
                                        .buttonStyle(.plain).font(.system(size: 13))
                                        .padding(.horizontal, 12).padding(.vertical, 8)
                                        .background(Color.primary.opacity(0.08), in: Capsule())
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
        let user = role == "user"
        let rich = try? AttributedString(markdown:text,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))
        return VStack(alignment:.leading,spacing:2) {
            Text(user ? AttributedString(text) : rich ?? AttributedString(text))
                .font(.body).lineSpacing(4).textSelection(.enabled)
                .foregroundStyle(user ? Color(uiColor:UIColor { $0.userInterfaceStyle == .dark ? .white : UIColor(red:0.05,green:0.27,blue:0.54,alpha:1) }) : PhoneTheme.ink)
                .padding(.horizontal,user ? 16 : 0).padding(.vertical,user ? 11 : 0)
                .background(user ? Color.blue.opacity(0.11) : .clear,in:RoundedRectangle(cornerRadius:22))
                .contextMenu {
                    Button { UIPasteboard.general.string = text } label: { Label(PhoneCopy.text("Copy","Копировать"),systemImage:"doc.on.doc") }
                    if user {
                        Button { if macMode { request = text; inputFocused = true } else { phoneDraft = text; phoneFocused = true } } label: { Label(PhoneCopy.text("Edit as new","Изменить и отправить снова"),systemImage:"pencil") }
                    }
                    ShareLink(item:text)
                }
            if !user {
                HStack(spacing:0) {
                    Button {
                        UIPasteboard.general.string = text
                        copied = text
                        Task { try? await Task.sleep(for:.seconds(1.5)); if copied == text { copied = "" } }
                    } label: { Image(systemName:copied == text ? "checkmark" : "doc.on.doc").frame(width:40,height:42) }.accessibilityLabel(PhoneCopy.text("Copy","Копировать"))
                    Button { playMessage(text) } label: { Image(systemName:"speaker.wave.2").frame(width:40,height:42) }.accessibilityLabel(PhoneCopy.text("Read aloud","Озвучить"))
                    if !macMode && phoneChat.messages.last?.text == text && !locked {
                        Button { if phoneChat.hasKey { job = Task { await phoneChat.retry() } } else { showsKeyEditor = true } } label: { Image(systemName:"arrow.triangle.2.circlepath").frame(width:40,height:42) }.accessibilityLabel(PhoneCopy.text("Retry","Повторить"))
                    }
                    ShareLink(item:text) { Image(systemName:"square.and.arrow.up").frame(width:40,height:42) }.accessibilityLabel(PhoneCopy.text("Share","Поделиться"))
                }.font(.system(size:15)).foregroundStyle(.secondary).buttonStyle(.plain).padding(.leading,-10)
            }
        }.padding(.leading,user ? 40 : 0).frame(maxWidth:.infinity,alignment:user ? .trailing : .leading)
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
                        .foregroundStyle(PhoneTheme.canvas)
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
                .strokeBorder(inputFocused ? PhoneTheme.accent : Color.primary.opacity(0.14))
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
                .font(.system(size: 14)).lineSpacing(3).foregroundStyle(Color.primary.opacity(0.58))
            if endpoint == nil {
                Text(PhoneCopy.text("Use the address shown in Mac settings.", "Введите адрес из настроек на Mac."))
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("192.168.1.10:12345", text: $macAddress)
                    .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never)
                    .padding(14).background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))

                Button(PhoneCopy.text("Request code", "Запросить код")) {
                    if let target { selectMac(target) }
                }
                .disabled(target == nil || link.connecting)

            }
            if endpoint != nil {
            TextField("000000", text: $pairingCode).keyboardType(.numberPad)
                .font(.system(size: 28, weight: .medium, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center).padding(15)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.8))
                .onChange(of: pairingCode) { _, value in
                    pairingCode = String(value.filter(\.isNumber).prefix(6))
                }
            Button(PhoneCopy.text("Connect", "Подключить")) {
                guard let target else { return }
                Task { await link.connect(target, code: pairingCode); if link.paired { showDevices = false } }
            }
            .font(.system(size: 16, weight: .medium)).foregroundStyle(PhoneTheme.canvas)
            .frame(maxWidth: .infinity).padding(14).background(PhoneTheme.ink, in: Capsule())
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
    static let canvas = Color(uiColor: .systemBackground)
    static let card = Color(uiColor: .secondarySystemBackground)
    static let ink = Color.primary
    static let accent = Color.blue
}

private struct AdaptiveGlassSurface<S: Shape>: ViewModifier {
    let shape: S

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content.background(Color.primary.opacity(0.065), in: shape)
        }
        #else
            content.background(Color.primary.opacity(0.065), in: shape)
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

    private var label: some View { Text(title).foregroundStyle(Color.primary.opacity(0.68)) }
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

        var document: String?
        var web: Bool?
        var draw: Bool?

        init(role: String, text: String) {
            self.id = UUID()
            self.role = role
            self.text = text
        }
    }

    struct ThreadItem: Identifiable,Codable {
        let id: UUID
        var title: String
        var entries: [Entry]
        var pinned: Bool?
    }
    @Published private(set) var messages: [Entry] = []
    @Published private(set) var chats: [ThreadItem] = []
    @Published private(set) var current = UUID()
    @Published private(set) var partial = ""
    @Published private(set) var progress = ""
    @Published private(set) var recording = false
    @Published private(set) var reachedLimit = false
    @Published private(set) var temporary = false
    private var sessionPhotos: [UUID:Data] = [:]
    private var recorder: AVAudioRecorder?
    private let historyURL = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("DoppikoChats",isDirectory:true)
    private var index: URL { historyURL.appendingPathComponent("index.json") }
    private func restore() {
        do {
            try FileManager.default.createDirectory(at:historyURL,withIntermediateDirectories:true)
            if FileManager.default.fileExists(atPath:index.path) {
                chats = try JSONDecoder().decode([ThreadItem].self,from:Data(contentsOf:index))
                if let first = chats.first { open(first.id) }
            } else if let old = UserDefaults.standard.data(forKey:Self.historyKey) {
                messages = try JSONDecoder().decode([Entry].self,from:old)
                saveHistory()
                if FileManager.default.fileExists(atPath:index.path) { UserDefaults.standard.removeObject(forKey:Self.historyKey) }
            }
        } catch { writeBlocked = true; self.error = PhoneCopy.text("Cannot open history","Не удалось открыть историю") }
    }
    private var writeBlocked = false
    private func persist() {
        guard !writeBlocked else { return }
        do { try JSONEncoder().encode(chats).write(to:index,options:[.atomic,.completeFileProtection]) }
        catch { self.error = PhoneCopy.text("Cannot save history","Не удалось сохранить историю") }
    }
    private func saveHistory() {
        guard !temporary, let first = messages.first else { return }
        let title = chats.first(where:{$0.id == current})?.title ?? String(first.text.prefix(65))
        let pinned = chats.first { $0.id == current }?.pinned
        chats.removeAll { $0.id == current }
        chats.insert(ThreadItem(id:current,title:title,entries:messages,pinned:pinned),at:0)
        persist()
    }
    func filtered(_ query:String) -> [ThreadItem] {
        let ordered = chats.filter { $0.pinned == true } + chats.filter { $0.pinned != true }
        return ordered.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.entries.contains { $0.text.localizedCaseInsensitiveContains(query) } }
    }
    func pin(_ id:UUID) {
        guard let i = chats.firstIndex(where:{$0.id == id}) else { return }
        chats[i].pinned = chats[i].pinned != true
        persist()
    }
    func open(_ id:UUID?, temporary:Bool = false) {
        guard !busy else { return }
        sessionPhotos.removeAll()
        self.temporary = temporary
        current = id ?? UUID()
        messages = chats.first { $0.id == current }?.entries ?? []
        error = nil
    }
    func rename(_ id:UUID?,_ name:String) {
        guard let i = chats.firstIndex(where:{$0.id == id}), !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        chats[i].title = name
        persist()
    }
    func delete(_ id:UUID?) {
        guard !busy,let item = chats.first(where:{$0.id == id}) else { return }
        chats.removeAll { $0.id == id }
        if current == id { open(nil) }
        persist()
        for entry in item.entries { try? FileManager.default.removeItem(at:imageURL(entry.id)) }
    }
    private func imageURL(_ id:UUID) -> URL { historyURL.appendingPathComponent(id.uuidString + ".img") }
    func image(_ id:UUID) -> Data? {
        temporary ? sessionPhotos[id] : (try? Data(contentsOf:imageURL(id), options:.mappedIfSafe))
    }
    private func saveImage(_ data:Data, id:UUID) throws {
        if temporary { sessionPhotos[id] = data }
        else { try data.write(to:imageURL(id),options:[.atomic,.completeFileProtection]) }
    }

    @Published private(set) var hasKey = false
    @Published private(set) var busy = false
    @Published private(set) var error: String?

    private static let historyKey = "doppiko.phone.local-chat"
    private static let keyQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.doppiko.phone.openai",
        kSecAttrAccount as String: "user"
    ]

    init() {
        restore()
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

    private func request(_ path:String, key:String) -> URLRequest {
        var req = URLRequest(url:URL(string:"https://api.openai.com/v1/" + path)!,timeoutInterval:180)
        req.httpMethod = "POST"
        req.setValue("Bearer " + key,forHTTPHeaderField:"Authorization")
        return req
    }
    func retry() async {
        guard !busy,let last = messages.last,last.role == "assistant",let prompt = messages.dropLast().last,prompt.role == "user" else { return }
        await send(prompt.text,photo:image(prompt.id),document:prompt.document ?? "",web:prompt.web == true,draw:prompt.draw == true,regenerate:true)
    }
    func send(_ text:String,photo:Data?,document:String,web:Bool,draw:Bool,regenerate:Bool = false) async {
        guard !busy,let key = Self.apiKey() else { return }
        busy = true
        error = nil
        partial = ""
        progress = draw ? PhoneCopy.text("Creating image…","Создаю изображение…") : PhoneCopy.text("Thinking…","Думаю…")
        defer { busy = false; partial = "" }
        do {
            if !regenerate {
                var entry = Entry(role:"user",text:text)
                entry.document = document.isEmpty ? nil : document
                entry.web = web
                entry.draw = draw
                if let photo { try saveImage(photo,id:entry.id) }
                messages.append(entry)
                saveHistory()
            }
            let context = messages.dropLast(regenerate ? 1 : 0).suffix(20)
            var input = [[String:Any]]()
            for message in context {
                let content = message.text + (message.document.map { "\n\n<document>\n" + $0 + "\n</document>" } ?? "")
                if message.role == "user",let data = image(message.id) {
                    input.append(["role":"user","content":[["type":"input_text","text":content],["type":"input_image","image_url":"data:image/jpeg;base64," + data.base64EncodedString()]]])
                } else { input.append(["role":message.role,"content":content]) }
            }
            var payload:[String:Any] = ["model":"gpt-5-mini","store":false,"stream":true,"input":input,"max_output_tokens":8192,"reasoning":["effort":web || draw ? "low" : "minimal"]]
            if !temporary,let instructions = UserDefaults.standard.string(forKey:"doppiko.instructions"), !instructions.isEmpty {
                payload["instructions"] = instructions
            }
            if web || draw {
                payload["tools"] = [["type":draw ? "image_generation" : "web_search"]]
                payload["tool_choice"] = "required"
            }
            var req = request("responses",key:key)
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject:payload)
            let (stream,response) = try await URLSession.shared.bytes(for:req)
            defer { stream.task.cancel() }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                error = PhoneCopy.text("OpenAI API error","Ошибка API OpenAI") + " (\(code))"
                return
            }
            var generated:Data?
            var done = false
            for try await line in stream.lines {
                try Task.checkCancellation()
                guard line.hasPrefix("data:"),let event = try? JSONSerialization.jsonObject(with:Data(line.dropFirst(5).utf8)) as? [String:Any] else { continue }
                switch event["type"] as? String {
                case "response.output_text.delta","response.refusal.delta": partial += event["delta"] as? String ?? ""
                case "response.output_item.done":
                    if let item = event["item"] as? [String:Any],item["type"] as? String == "image_generation_call",let b64 = item["result"] as? String { generated = Data(base64Encoded:b64) }
                case "response.completed": done = true
                case "response.failed","error": throw URLError(.badServerResponse)
                default: break
                }
                if done { break }
            }
            try Task.checkCancellation()
            guard done && (!partial.isEmpty || generated != nil) else { throw URLError(.cannotDecodeContentData) }
            let answer = Entry(role:"assistant",text:partial.isEmpty ? PhoneCopy.text("Image created","Изображение готово") : partial)
            if let generated { try saveImage(generated,id:answer.id) }
            if regenerate,let old = messages.popLast() {
                if temporary { sessionPhotos[old.id] = nil }
                else { try? FileManager.default.removeItem(at:imageURL(old.id)) }
            }
            messages.append(answer)
            saveHistory()
        } catch {
            if !Task.isCancelled { self.error = PhoneCopy.text("Could not finish the response. Check your connection and API access.","Ответ прервался. Проверьте сеть и доступ к API.") }
        }
    }
    func listen() async {
        guard !busy && !recording else { return }
        error = nil
        guard await AVAudioApplication.requestRecordPermission() else {
            error = PhoneCopy.text("Allow microphone access in Settings","Разрешите доступ к микрофону в настройках")
            return
        }
        guard !Task.isCancelled, !recording, !busy else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker])
            try session.setActive(true)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".m4a")
            recorder = try AVAudioRecorder(url:url,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:24000,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:64000])
            guard recorder?.record(forDuration:120) == true else { throw URLError(.cannotCreateFile) }
            recording = true
            reachedLimit = false
            Task { [weak self] in
                try? await Task.sleep(for:.seconds(120))
                if self?.recorder?.url == url { self?.reachedLimit = true }
            }
        } catch { cancelAudio(); self.error = PhoneCopy.text("Recording failed","Не удалось начать запись") }
    }
    func cancelAudio() {
        recorder?.stop()
        recorder?.deleteRecording()
        recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
    }
    func transcribe() async -> String? {
        guard let recorder, let key = Self.apiKey() else { cancelAudio(); return nil }
        recorder.stop()
        let data = try? Data(contentsOf:recorder.url)
        cancelAudio()
        guard let data else { return nil }
        busy = true
        progress = PhoneCopy.text("Transcribing…","Распознаю речь…")
        defer { busy = false }
        do {
            let b = UUID().uuidString
            var req = request("audio/transcriptions",key:key)
            req.setValue("multipart/form-data; boundary="+b,forHTTPHeaderField:"Content-Type")
            var body = Data("--\(b)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8)
            body.append(data)
            body.append(Data("\r\n--\(b)--\r\n".utf8))
            req.httpBody = body
            let (result,_) = try await URLSession.shared.data(for:req)
            guard let obj = try JSONSerialization.jsonObject(with:result) as? [String:Any],let transcript = obj["text"] as? String else { throw URLError(.cannotParseResponse) }
            return transcript
        } catch { if !Task.isCancelled { self.error = PhoneCopy.text("Transcription failed","Не удалось распознать речь") }; return nil }
    }
}
