import SwiftUI
import Network
import UIKit

@main
struct DoppikoPhoneApp: App {
    @StateObject private var link = PhoneLink()
    @State private var request = ""
    @State private var pairingTarget: PairingSelection?
    @State private var pairingCode = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ZStack {
                ZStack {
                    Color(red: 0.025, green: 0.03, blue: 0.042)
                    RadialGradient(colors: [Color.white.opacity(0.055), .clear], center: .topLeading,
                                   startRadius: 8, endRadius: 560)
                }.ignoresSafeArea()
                VStack(spacing: 0) {
                    header
                    if link.paired { connectedContent } else { pairingContent }
                    if link.paired { composer }
                }
                .foregroundStyle(.white)
            }
            .preferredColorScheme(.dark)
            .task { link.start() }
            .onChange(of: scenePhase) { _, phase in link.setForeground(phase == .active) }
            .sheet(item: $pairingTarget) { selection in
                pairingSheet(selection.result)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle").font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
            Text("Doppiko").font(.system(size: 19, weight: .semibold)).tracking(-0.35)
            Spacer()
            Circle().fill(link.paired ? Color.green : Color.white.opacity(0.34)).frame(width: 6, height: 6)
            Text(link.paired ? link.connectedName : PhoneCopy.text("Mac not connected", "Mac не подключён"))
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.66))
                .lineLimit(1).truncationMode(.middle)
            if link.paired {
                Button { link.disconnect() } label: { Image(systemName: "rectangle.portrait.and.arrow.right") }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7)).padding(.leading, 6)
            }
        }
        .padding(.horizontal, 22).padding(.top, 10).padding(.bottom, 12)
    }

    private var pairingContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 9) {
                    Text(PhoneCopy.text("Your Mac. Always within reach.", "Ваш Mac. Всегда рядом."))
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
                                pairingTarget = PairingSelection(result: mac)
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
                Text(link.status).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.66)).lineLimit(1)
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

            if let screen = link.screen, link.screenAvailable {
                Image(uiImage: screen)
                    .resizable().scaledToFit()
                    .frame(maxWidth: .infinity).frame(height: 226)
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

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(link.messages.suffix(36)) { message in
                            messageBubble(message.role, message.text).id(message.id)
                        }
                        if !link.streaming.isEmpty { messageBubble("assistant", link.streaming).id("streaming-message") }
                    }.padding(.horizontal, 18).padding(.vertical, 12)
                }
                .scrollIndicators(.hidden)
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
            Text(text).font(.system(size: 15)).lineSpacing(4)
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
            }.buttonStyle(.plain).disabled((link.busy || link.sending) && !link.listening)
            TextField(link.listening
                      ? PhoneCopy.text("Listening · tap ■ to send", "Говорите · нажмите ⏹ для отправки")
                      : PhoneCopy.text("Ask Doppiko…", "Скажите Doppiko…"), text: $request, axis: .vertical)
                .lineLimit(1...4).font(.system(size: 15)).padding(.vertical, 12)
                .disabled(link.listening || link.busy || link.sending)
                .padding(.leading, 4)
            Button {
                let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                request = ""
                Task { await link.send(text) }
            } label: {
                Image(systemName: "arrow.up").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.black).frame(width: 42, height: 42).background(.white, in: Circle())
            }.buttonStyle(.plain).disabled(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || link.busy || link.sending)
                .padding(4).accessibilityLabel(PhoneCopy.text("Send message", "Отправить сообщение"))
        }
        .background(RoundedRectangle(cornerRadius: 26, style: .continuous).fill(.white.opacity(0.035)))
        .modifier(AdaptiveGlassSurface(shape: RoundedRectangle(cornerRadius: 26, style: .continuous)))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(.white.opacity(0.085), lineWidth: 0.7))
        .overlay(alignment: .topLeading) {
            if !link.transcriptPreview.isEmpty {
                Text(link.transcriptPreview).font(.system(size: 11)).foregroundStyle(.white.opacity(0.56))
                    .lineLimit(1).padding(.horizontal, 16).offset(y: -20)
            }
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 10)
    }

    private func pairingSheet(_ result: NWBrowser.Result) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(PhoneCopy.text("Connect your Mac", "Подключить Mac"))
                .font(.system(size: 25, weight: .medium)).tracking(-0.5)
            Text(PhoneCopy.text("Open Doppiko settings on your Mac and enter the one-time code shown there.",
                                "Откройте настройки Doppiko на Mac и введите одноразовый код с этого экрана."))
                .font(.system(size: 14)).lineSpacing(3).foregroundStyle(.white.opacity(0.58))
            TextField("000000", text: $pairingCode).keyboardType(.numberPad)
                .font(.system(size: 28, weight: .medium, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center).padding(15)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 0.8))
                .onChange(of: pairingCode) { _, value in
                    pairingCode = String(value.filter(\.isNumber).prefix(6))
                }
            Button(PhoneCopy.text("Connect", "Подключить")) {
                Task { await link.connect(result, code: pairingCode); if link.paired { pairingTarget = nil } }
            }
            .font(.system(size: 16, weight: .medium)).foregroundStyle(.black)
            .frame(maxWidth: .infinity).padding(14).background(.white, in: Capsule())
            .disabled(pairingCode.count != 6)
            .opacity(pairingCode.count == 6 ? 1 : 0.42)
            .accessibilityHint(PhoneCopy.text("Enter the six-digit code shown in Doppiko settings on your Mac",
                                              "Введите шестизначный код, показанный в настройках Doppiko на Mac"))
        }
        .padding(24).padding(.top, 12)
        .presentationBackground(.ultraThinMaterial)
    }

    private func serviceName(_ result: NWBrowser.Result) -> String {
        if case let .service(name, _, _, _) = result.endpoint { return name }
        return "Doppiko Mac"
    }

    private struct PairingSelection: Identifiable {
        let id = UUID()
        let result: NWBrowser.Result
    }
}

private struct AdaptiveGlassSurface<S: Shape>: ViewModifier {
    let shape: S

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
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
