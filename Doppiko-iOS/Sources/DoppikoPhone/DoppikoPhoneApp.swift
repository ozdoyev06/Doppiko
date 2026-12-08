import SwiftUI
import Network
import UIKit

@main
struct DoppikoPhoneApp: App {
    @StateObject private var link = PhoneLink()
    @State private var request = ""
    @State private var pairingTarget: PairingSelection?
    @State private var pairingCode = ""
    @State private var macAddress = ""
    @State private var showScreen = false
    @State private var showHistory = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
            ZStack {
                Color(red: 20/255, green: 20/255, blue: 25/255).ignoresSafeArea()
                VStack(spacing: 0) {
                    if link.paired { connectedContent } else { pairingContent }
                    if link.paired { composer }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(PhoneTheme.ink)
            }
            .navigationTitle("Doppiko")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if link.paired {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showHistory = true } label: {
                            Label(PhoneCopy.text("History", "История"), systemImage: "sidebar.left")
                        }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { showScreen.toggle(); link.setScreenVisible(showScreen) } label: {
                            Label(PhoneCopy.text("Mac screen", "Экран Mac"), systemImage: showScreen ? "bubble.left" : "display")
                        }
                        Menu {
                            Button { link.disconnect() } label: {
                                Label(PhoneCopy.text("Disconnect", "Отключиться"), systemImage: "rectangle.portrait.and.arrow.right")
                            }
                        } label: {
                            Label(PhoneCopy.text("Mac connection", "Подключение Mac"), systemImage: "ellipsis")
                        }
                    }
                }
            }
            }
            .preferredColorScheme(.dark)
            .sheet(isPresented: $showHistory) { history }

            .onChange(of: link.paired) { _, paired in
                if !paired { showScreen = false; link.setScreenVisible(false) }
            }
            .task { link.start() }
            .onChange(of: scenePhase) { _, phase in link.setForeground(phase == .active) }
            .sheet(item: $pairingTarget) { selection in
                pairingSheet(selection.endpoint)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .task {
                        if let endpoint = selection.endpoint { await link.beginPairing(endpoint) }
                    }
            }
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
            showScreen = false
            link.setScreenVisible(false)
            showHistory = false
        }
    }

    private var pairingContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 9) {
                    Text(PhoneCopy.text("Connect your Mac", "Подключить Mac"))
                        .font(.system(size: 32, weight: .medium)).tracking(-1.05)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(PhoneCopy.text("Connect to Doppiko on your Mac to view its screen and continue tasks from your iPhone.",
                                        "Подключитесь к Doppiko на Mac, чтобы видеть экран и продолжать задачи с iPhone."))
                        .font(.system(size: 15)).lineSpacing(4)
                        .foregroundStyle(.white.opacity(0.58))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if link.macs.isEmpty {
                    discoveryCard
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(PhoneCopy.text("Macs on this network", "Mac в этой сети")).font(.system(size: 14, weight: .medium))
                            Spacer()
                            Text("\(link.macs.count)").font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        ForEach(Array(link.macs.enumerated()), id: \.offset) { _, mac in
                            Button {
                                pairingCode = ""
                                pairingTarget = PairingSelection(endpoint: mac.endpoint)
                            } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "laptopcomputer")
                                        .font(.system(size: 20, weight: .regular))
                                        .frame(width: 42, height: 42)
                                        .background(.white.opacity(0.07), in: Circle())
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(serviceName(mac)).font(.system(size: 15, weight: .medium))
                                        Text(PhoneCopy.text("Tap to connect", "Нажмите, чтобы подключить"))
                                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.52))
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.56))
                                }
                                .padding(15)
                                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                                .modifier(AdaptiveGlassSurface(shape: RoundedRectangle(cornerRadius: 22, style: .continuous)))
                                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                                    .stroke(.white.opacity(0.08), lineWidth: 0.7))
                            }.buttonStyle(.plain)
                        }
                    }
                }

                Button {
                    macAddress = ""
                    pairingCode = ""
                    pairingTarget = PairingSelection(endpoint: nil)
                } label: {
                    Label(PhoneCopy.text("Connect by address", "Подключить по адресу"), systemImage: "link")
                }.buttonStyle(.plain)
                Text(link.status).font(.footnote).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield").font(.system(size: 12, weight: .medium))
                    Text(PhoneCopy.text("Pair with a one-time code over your local network.",
                                        "Сопряжение по одноразовому коду в вашей локальной сети"))
                        .font(.system(size: 12)).lineSpacing(2)
                }
                .foregroundStyle(.white.opacity(0.45))
                .padding(.top, 2)
            }
            .padding(.horizontal, 22).padding(.top, 24).padding(.bottom, 28)
        }
        .scrollIndicators(.hidden)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var discoveryCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                ZStack {
                    Circle().fill(.white.opacity(0.06)).frame(width: 54, height: 54)
                    Image(systemName: "macbook.and.iphone")
                        .font(.system(size: 23, weight: .regular))
                        .foregroundStyle(.white.opacity(0.9))
                }
                Spacer()
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small).tint(.white.opacity(0.82))
                    Text(PhoneCopy.text("Searching", "Поиск")).font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 11).padding(.vertical, 8)
                .background(.white.opacity(0.07), in: Capsule())
                .foregroundStyle(.white.opacity(0.72))
            }

            VStack(alignment: .leading, spacing: 7) {
                Text(PhoneCopy.text("Open Doppiko on your Mac", "Откройте Doppiko на Mac"))
                    .font(.system(size: 20, weight: .medium)).tracking(-0.35)
                Text(PhoneCopy.text("Keep both devices on the same Wi-Fi network. Your Mac will appear here automatically.",
                                    "Оба устройства должны быть подключены к одной Wi-Fi сети. Mac появится здесь автоматически."))
                    .font(.system(size: 14)).lineSpacing(4).foregroundStyle(.white.opacity(0.58))
            }

            Button { link.refreshDiscovery() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold))
                    Text(PhoneCopy.text("Refresh search", "Обновить поиск")).font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(.white, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 26, style: .continuous).fill(.white.opacity(0.035)))
        .modifier(AdaptiveGlassSurface(shape: RoundedRectangle(cornerRadius: 26, style: .continuous)))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous)
            .stroke(.white.opacity(0.09), lineWidth: 0.75))
    }

    private var connectedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Circle().fill(link.busy ? Color.orange : Color.green).frame(width: 6, height: 6)
                Text(link.requestError ?? link.status).font(.system(size: 12, weight: .medium))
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

            if showScreen {
            if let screen = link.screen, link.screenAvailable {
                Image(uiImage: screen)
                    .resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.25))
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        HStack(spacing: 6) {
                            Circle().fill(Color.green).frame(width: 5, height: 5)
                            Text(PhoneCopy.text("MAC SCREEN", "ЭКРАН MAC"))
                                .font(.system(size: 9, weight: .semibold)).tracking(0.6)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule()).padding(11)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(.white.opacity(0.08), lineWidth: 0.8))
                    .padding(.horizontal, 14)
            } else {
                RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.white.opacity(0.04))
                    .frame(height: 150)
                    .overlay {
                        Label(link.screenAvailable
                              ? PhoneCopy.text("Receiving your Mac screen…", "Получаю экран Mac…")
                              : PhoneCopy.text("Mac screen unavailable · check Screen Recording on your Mac",
                                               "Экран Mac недоступен · проверьте запись экрана на Mac"),
                              systemImage: "display")
                            .font(.system(size: 13)).foregroundStyle(.white.opacity(0.52))
                            .multilineTextAlignment(.center).padding(.horizontal, 20)
                    }
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(.white.opacity(0.07), lineWidth: 0.7))
                    .padding(.horizontal, 14)
            }

            } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if !link.messages.contains(where: { $0.role == "user" }) && link.streaming.isEmpty {
                            VStack(alignment: .leading, spacing: 18) {
                                mark(66)
                                Text(PhoneCopy.text("How can I help?", "Чем помочь?"))
                                    .font(.system(size: 38, weight: .medium)).tracking(-1)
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
        }
        .padding(.top, 6).frame(maxHeight: .infinity, alignment: .top)
    }

    private func messageBubble(_ role: String, _ text: String) -> some View {
        HStack {
            if role == "user" { Spacer(minLength: 35) }
            Text(text).font(.system(size: 15)).foregroundStyle(PhoneTheme.ink).lineSpacing(4)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(role == "user" ? .white.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            if role != "user" { Spacer(minLength: 28) }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Button { Task { await link.toggleListening() } } label: {
                Image(systemName: link.listening ? "stop.fill" : "mic")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(link.listening ? Color.orange : Color.white.opacity(0.78))
                    .frame(width: 42, height: 46)
            }.buttonStyle(.plain).disabled((link.busy || link.sending || !link.connected) && !link.listening)
            TextField(link.listening
                      ? PhoneCopy.text("Listening · tap ■ to send", "Говорите · нажмите ⏹ для отправки")
                      : PhoneCopy.text("Ask Doppiko…", "Скажите Doppiko…"), text: $request, axis: .vertical)
                .lineLimit(1...4).font(.system(size: 15)).padding(.vertical, 12)
                .disabled(link.listening || link.busy || link.sending || !link.connected)
                .padding(.leading, 4)
            Button {
                let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                Task { if await link.send(text), request.trimmingCharacters(in: .whitespacesAndNewlines) == text { request = "" } }
            } label: {
                Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.black).frame(width: 42, height: 42).background(.white, in: Circle())
            }.buttonStyle(.plain).disabled(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || link.busy || link.sending || !link.connected)
                .padding(4).accessibilityLabel(PhoneCopy.text("Send message", "Отправить сообщение"))
        }
        .modifier(AdaptiveGlassSurface(shape: RoundedRectangle(cornerRadius: 26, style: .continuous)))
        .overlay(alignment: .topLeading) {
            if !link.transcriptPreview.isEmpty {
                Text(link.transcriptPreview).font(.system(size: 11)).foregroundStyle(.white.opacity(0.56))
                    .lineLimit(1).padding(.horizontal, 16).offset(y: -20)
            }
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 10)
    }

    private func pairingSheet(_ endpoint: NWEndpoint?) -> some View {
        let target = endpoint ?? manualEndpoint
        return VStack(alignment: .leading, spacing: 18) {
            Text(PhoneCopy.text("Connect your Mac", "Подключить Mac"))
                .font(.system(size: 25, weight: .medium)).tracking(-0.5)
            Text(PhoneCopy.text("Open Doppiko settings on your Mac and enter the one-time code shown there.",
                                "Откройте настройки Doppiko на Mac и введите одноразовый код с этого экрана."))
                .font(.system(size: 14)).lineSpacing(3).foregroundStyle(.white.opacity(0.58))
            if endpoint == nil {
                Text(PhoneCopy.text("Use the address shown in Mac settings.", "Введите адрес из настроек на Mac."))
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("192.168.1.10:12345", text: $macAddress)
                    .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never)
                    .padding(14).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    .onChange(of: macAddress) { _, _ in
                        guard let endpoint = manualEndpoint else { return }
                        Task { await link.beginPairing(endpoint) }
                    }
            }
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
                Task { await link.connect(target, code: pairingCode); if link.paired { pairingTarget = nil } }
            }
            .font(.system(size: 16, weight: .medium)).foregroundStyle(.black)
            .frame(maxWidth: .infinity).padding(14).background(.white, in: Capsule())
            .disabled(pairingCode.count != 6 || target == nil || link.connecting)
            .opacity(pairingCode.count == 6 ? 1 : 0.42)
            .accessibilityHint(PhoneCopy.text("Enter the six-digit code shown in Doppiko settings on your Mac",
                                              "Введите шестизначный код, показанный в настройках Doppiko на Mac"))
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
    static let ink = Color(red: 246/255, green: 241/255, blue: 231/255)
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
