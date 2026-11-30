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
                Color(red: 0.035, green: 0.04, blue: 0.055).ignoresSafeArea()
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
            Image(systemName: "sparkle").font(.system(size: 19, weight: .medium))
            Text("Doppiko").font(.system(size: 20, weight: .semibold))
            Spacer()
            Circle().fill(link.paired ? .green : .gray.opacity(0.6)).frame(width: 7, height: 7)
            Text(link.paired ? link.connectedName : "Mac не подключён")
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.68))
            if link.paired {
                Button { link.disconnect() } label: { Image(systemName: "rectangle.portrait.and.arrow.right") }
                    .buttonStyle(.plain).padding(.leading, 6)
            }
        }
        .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 12)
    }

    private var pairingContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Ваш Mac").font(.system(size: 30, weight: .medium)).tracking(-0.7)
                Text(link.status).font(.system(size: 14)).foregroundStyle(.white.opacity(0.55))
            }
            if link.macs.isEmpty {
                ContentUnavailableView("Ищем Mac", systemImage: "macbook.and.iphone",
                                       description: Text("Откройте Doppiko на Mac и подключите устройства к одной сети."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 9) {
                        ForEach(Array(link.macs.enumerated()), id: \.offset) { _, mac in
                            Button { pairingCode = ""; pairingTarget = PairingSelection(result: mac) } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "laptopcomputer").font(.system(size: 21))
                                    Text(serviceName(mac)).font(.system(size: 16, weight: .medium))
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.4))
                                }.padding(16)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20).padding(.top, 24)
    }

    private var connectedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(link.busy ? .orange : .green).frame(width: 6, height: 6)
                Text(link.status).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                Spacer(minLength: 4)
                if link.busy {
                    Button { Task { await link.stopTask() } } label: {
                        Label("Стоп", systemImage: "stop.fill").font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 20).padding(.bottom, 2)

            if let screen = link.screen, link.screenAvailable {
                Image(uiImage: screen)
                    .resizable().scaledToFit()
                    .frame(maxHeight: 230)
                    .clipShape(RoundedRectangle(cornerRadius: 17))
                    .overlay(alignment: .topTrailing) {
                        Label("LIVE", systemImage: "circle.fill").font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule()).padding(10)
                    }
                    .padding(.horizontal, 16)
            } else {
                RoundedRectangle(cornerRadius: 17).fill(.white.opacity(0.05))
                    .frame(height: 125)
                    .overlay {
                        Label(link.screenAvailable ? "Получаю экран Mac…" : "Экран Mac недоступен · проверьте запись экрана на Mac",
                              systemImage: "display")
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.48))
                            .multilineTextAlignment(.center).padding(.horizontal, 20)
                    }
                    .padding(.horizontal, 16)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(link.messages.suffix(36)) { message in
                            messageBubble(message.role, message.text).id(message.id)
                        }
                        if !link.streaming.isEmpty { messageBubble("assistant", link.streaming).id("streaming-message") }
                    }.padding(.horizontal, 18).padding(.vertical, 10)
                }
                .onChange(of: link.messages.count) { _, _ in
                    if let last = link.messages.last { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
                .onChange(of: link.streaming) { _, value in
                    if !value.isEmpty { withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("streaming-message", anchor: .bottom) } }
                }
            }
        }
        .padding(.top, 8)
    }

    private func messageBubble(_ role: String, _ text: String) -> some View {
        HStack {
            if role == "user" { Spacer(minLength: 35) }
            Text(text).font(.system(size: 15)).lineSpacing(3)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .background(role == "user" ? .white.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 18))
            if role != "user" { Spacer(minLength: 28) }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Button { Task { await link.toggleListening() } } label: {
                Image(systemName: link.listening ? "stop.fill" : "mic")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(link.listening ? .orange : .white.opacity(0.76))
                    .frame(width: 44, height: 48)
            }.buttonStyle(.plain).disabled((link.busy || link.sending) && !link.listening)
            TextField(link.listening ? "Говорите · нажмите ⏹ для отправки" : "Скажите Doppiko…", text: $request, axis: .vertical)
                .lineLimit(1...4).font(.system(size: 15)).padding(.vertical, 13)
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
                .padding(5)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 25))
        .overlay(RoundedRectangle(cornerRadius: 25).stroke(.white.opacity(0.09), lineWidth: 0.7))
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
            Text("Подключить Mac").font(.system(size: 24, weight: .medium))
            Text("Откройте Настройки Doppiko на Mac и введите показанный там одноразовый код.")
                .font(.system(size: 14)).foregroundStyle(.white.opacity(0.58))
            TextField("000000", text: $pairingCode).keyboardType(.numberPad)
                .font(.system(size: 28, weight: .medium, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center).padding(15)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                .onChange(of: pairingCode) { _, value in
                    pairingCode = String(value.filter(\.isNumber).prefix(6))
                }
            Button("Подключить") {
                Task { await link.connect(result, code: pairingCode); if link.paired { pairingTarget = nil } }
            }
            .font(.system(size: 16, weight: .medium)).foregroundStyle(.black)
            .frame(maxWidth: .infinity).padding(14).background(.white, in: Capsule())
            .disabled(pairingCode.count != 6)
            .opacity(pairingCode.count == 6 ? 1 : 0.45)
        }
        .padding(24).padding(.top, 12).background(Color(red: 0.07, green: 0.08, blue: 0.1))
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
