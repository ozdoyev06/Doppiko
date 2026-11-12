import SwiftUI

struct MainView: View {
    @ObservedObject var model: AppModel
    var openConversation: () -> Void
    var showGuide: () -> Void
    var previewVoice: () -> Void
    @State private var historySearch = ""
    @State private var confirmClear = false

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(spacing: 0) {
                header
                APICooldownBanner(model: model).padding(.horizontal, 30)
                if model.page == .home {
                    VStack(spacing: 0) {
                        ChatTranscript(model: model, showCooldown: false) { model.page = .settings }
                        ChatComposer(model: model)
                    }
                } else {
                    ScrollView {
                        Group {
                            if model.page == .history { history }
                            else if model.page == .addons { AddonsView() }
                            else { settings }
                        }
                        .padding(.horizontal, 30).padding(.top, 20).padding(.bottom, 32)
                        .frame(maxWidth: 680).frame(maxWidth: .infinity, alignment: .leading)
                    }.scrollIndicators(.hidden)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DoppikoTheme.canvas)
        }
        .frame(minWidth: 620, minHeight: 440)
        .foregroundStyle(DoppikoTheme.ink)
        .background(DoppikoTheme.canvas)
        .preferredColorScheme(.dark).tint(DoppikoTheme.ink)
        .animation(model.reducedMotion ? nil : .easeInOut(duration: 0.2), value: model.page)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                DoppikoDropMark(size: 21, reducedMotion: model.reducedMotion)
                Text("doppiko").font(DoppikoTheme.brand(17)).tracking(-0.5)
            }
            .padding(.horizontal, 14).padding(.top, 48).padding(.bottom, 27)

            Button {
                model.newConversation(); model.page = .home
            } label: {
                Label("Новый разговор", systemImage: "square.and.pencil")
                    .font(DoppikoTheme.font(12, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 13).padding(.vertical, 11)
                    .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }.buttonStyle(.plain).padding(.bottom, 18)

            navigationItem(.home, title: "Разговор", symbol: "bubble.left")
            navigationItem(.history, title: "История", symbol: "clock")
            navigationItem(.addons, title: "Дополнения", symbol: "puzzlepiece.extension")
            Spacer(minLength: 30)
            navigationItem(.settings, title: "Настройки", symbol: "slider.horizontal.3")
            HStack(spacing: 5) {
                Text("⌃").font(.system(size: 13))
                Text("⌥").font(.system(size: 15))
                Text("Говорить").font(DoppikoTheme.font(11))
            }
            .foregroundStyle(DoppikoTheme.tertiary)
            .padding(.horizontal, 14).padding(.top, 15).padding(.bottom, 20)
        }
        .padding(.horizontal, 10)
        .frame(width: 174)
        .frame(maxHeight: .infinity)
        .background(Color(hex: 0x111111))
    }

    private func navigationItem(_ page: AppPage, title: String, symbol: String) -> some View {
        SidebarNavigationButton(title: title, symbol: symbol, selected: model.page == page,
                                reducedMotion: model.reducedMotion) { model.page = page }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(model.page == .home ? "Разговор" : model.page == .history ? "История" : model.page == .addons ? "Дополнения" : "Настройки")
                .font(DoppikoTheme.font(13, weight: .medium)).foregroundStyle(DoppikoTheme.muted)
            Spacer()
            IconButton(symbol: "macwindow", label: "Компактное окно", size: 30) { openConversation() }
            IconButton(symbol: "square.and.pencil", label: "Новый разговор", size: 30) {
                model.newConversation(); model.page = .home
            }
        }
        .padding(.horizontal, 25).padding(.top, 34).padding(.bottom, 12)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Ваши разговоры").font(DoppikoTheme.font(25, weight: .medium)).tracking(-0.65)
            TextField("Поиск", text: $historySearch).textFieldStyle(.plain)
                .font(DoppikoTheme.font(13)).padding(.horizontal, 15).padding(.vertical, 12)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            let filtered = model.sessions.filter {
                historySearch.isEmpty || $0.title.localizedCaseInsensitiveContains(historySearch)
                    || $0.messages.contains { $0.text.localizedCaseInsensitiveContains(historySearch) }
            }
            if filtered.isEmpty {
                Text(historySearch.isEmpty ? "Разговоров пока нет." : "Ничего не найдено.")
                    .font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.smoke).padding(.vertical, 16)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(filtered) { session in
                        HStack(spacing: 12) {
                            Button { model.openSession(session); model.page = .home } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(session.title).font(DoppikoTheme.font(13)).lineLimit(1)
                                    Text(session.messages.last?.text ?? "").font(DoppikoTheme.font(11))
                                        .foregroundStyle(DoppikoTheme.smoke).lineLimit(1)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Text(session.date, style: .date).font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.smoke)
                            IconButton(symbol: "trash", label: "Удалить разговор", size: 26) { model.deleteSession(session) }
                        }.padding(.vertical, 13)

                    }
                }
            }
            HStack {
                Text("Сохранено на этом Mac").foregroundStyle(DoppikoTheme.smoke)
                Spacer()
                Button("Очистить") { confirmClear = true }.buttonStyle(.plain)
                    .confirmationDialog("Удалить историю с этого Mac?", isPresented: $confirmClear) {
                        Button("Удалить", role: .destructive) { model.clearHistory() }
                        Button("Отмена", role: .cancel) { }
                    }
            }.font(DoppikoTheme.font(11))
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 32) {
            Text("Настройки").font(DoppikoTheme.font(25, weight: .medium)).tracking(-0.65)
            PermissionSetupView(model: model)
            section("OpenAI") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("GPT‑6.1 Terra").font(DoppikoTheme.font(13, weight: .medium))
                        Spacer()
                        Text(model.isKeyConfigured ? "Ключ сохранён" : "Нужен ключ API")
                            .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke)
                    }
                    SecureField(model.isKeyConfigured ? "Новый ключ API" : "Ключ API", text: $model.apiKeyDraft)
                        .textFieldStyle(.plain).font(DoppikoTheme.font(13)).padding(.horizontal, 15).padding(.vertical, 13)
                        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .onSubmit { model.saveAPIKey() }
                    HStack(spacing: 12) {
                        Button("Сохранить") { model.saveAPIKey() }.buttonStyle(DoppikoButtonStyle(primary: true)).disabled(model.apiKeyDraft.isEmpty)
                        Button("Проверить связь") { model.testConnection() }.buttonStyle(DoppikoButtonStyle()).disabled(!model.isKeyConfigured || model.isBusy)
                        Spacer(minLength: 8)
                        if model.isKeyConfigured { Button("Удалить ключ") { model.removeAPIKey() }.buttonStyle(.plain).font(DoppikoTheme.font(11)) }
                    }
                    Text(model.connectionStatus).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke)
                    Text("Ключ — в Keychain. Голос и выбранный экранный контекст обрабатываются OpenAI.")
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke).fixedSize(horizontal: false, vertical: true)
                }
            }
            section("Работа с Mac") {
                VStack(spacing: 17) {
                    setting("Контекст экрана", "Экран и жест курсора вместе с запросом.", value: $model.screenEnabled)
                    setting("Действия в приложениях", "Клики, ввод, прокрутка и рисунки.", value: $model.computerEnabled)
                    setting("Голосовой ответ", "Озвучивать короткий ответ через OpenAI.", value: $model.soundEnabled)
                    HStack {
                        Text("Проверка голоса").font(DoppikoTheme.font(13))
                        Spacer()
                        Button("Послушать") { previewVoice() }.buttonStyle(DoppikoButtonStyle()).disabled(!model.isKeyConfigured || model.isBusy)
                    }
                }
            }
            section("Управление") {
                VStack(spacing: 17) {
                    setting("Горячие клавиши", "⌃⌥ — голос, ⌥Пробел — окно, Esc — остановить.", value: $model.shortcutEnabled)
                    setting("Запуск по ⌃⌥, когда Doppiko закрыт", model.launcherStatus.isEmpty ? "Небольшой фоновый помощник открывает Doppiko без переключения окон." : model.launcherStatus, value: $model.launchWhenClosedEnabled)
                        .disabled(!model.shortcutEnabled)
                    setting("Окно поверх приложений", "Для компактного окна.", value: $model.alwaysOnTop)
                    setting("Меньше движения", "Сократить анимации.", value: $model.reducedMotion)
                }
            }
            section("Расходы") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(String(format: "≈ $%.3f", model.spentUSD)).font(DoppikoTheme.font(15, weight: .medium))
                        Spacer()
                        Text(String(format: "Лимит $%.2f", model.budgetLimitUSD)).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke)
                    }
                    Text("Локальная оценка Doppiko, не баланс OpenAI.")
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke)
                    setting("Дополнительная маршрутизация", "Decisions добавляет запрос; для скорости выключена.", value: $model.decisionsEnabled)
                }
            }
            if let error = model.lastError {
                Text(error).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.secondary).textSelection(.enabled)
            }
            Text("Doppiko \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
                .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(DoppikoTheme.font(11, weight: .medium)).foregroundStyle(DoppikoTheme.tertiary).textCase(.uppercase).tracking(0.6)
            content()
            Color.clear.frame(height: 4)
        }
    }

    private func setting(_ title: String, _ subtitle: String, value: Binding<Bool>) -> some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(DoppikoTheme.font(13))
                Text(subtitle).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

private struct SidebarNavigationButton: View {
    let title: String
    let symbol: String
    let selected: Bool
    let reducedMotion: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: symbol).font(.system(size: 14, weight: .regular)).frame(width: 18)
                Text(title).font(DoppikoTheme.font(12, weight: selected ? .medium : .regular))
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected || hovering ? DoppikoTheme.ink : DoppikoTheme.muted)
            .padding(.horizontal, 13).padding(.vertical, 11)
            .background(Color.white.opacity(selected ? 0.065 : hovering ? 0.035 : 0),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering = $0 }
        .animation(reducedMotion ? nil : .easeOut(duration: 0.16), value: hovering)
    }
}

struct PermissionSetupView: View {
    @ObservedObject var model: AppModel
    private var requesting: Bool { model.requestingPermission != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Доступ к Mac").font(DoppikoTheme.font(12, weight: .medium)).foregroundStyle(DoppikoTheme.smoke)
                Spacer()
                Button("Проверить") { model.refreshPermissions() }.buttonStyle(.plain)
                    .font(DoppikoTheme.font(11)).disabled(requesting)
            }
            permissionRow("Микрофон", kind: "microphone", granted: model.microphoneGranted)
            permissionRow("Экран", kind: "screen", granted: model.screenGranted)
            permissionRow("Универсальный доступ", kind: "accessibility", granted: model.accessibilityGranted)
            if model.permissionRestartNeeded {
                HStack(alignment: .top, spacing: 12) {
                    Text("После изменения доступа к экрану нужен перезапуск.")
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Перезапустить") { model.restartApplication() }.buttonStyle(DoppikoButtonStyle()).disabled(requesting)
                }
            }
            Color.clear.frame(height: 4)
        }
    }

    private func permissionRow(_ title: String, kind: String, granted: Bool) -> some View {
        HStack(spacing: 14) {
            Text(title).font(DoppikoTheme.font(13))
            Spacer(minLength: 8)
            if granted {
                Text("Готово").font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke)
            } else {
                Button(model.requestingPermission == kind ? "Ожидание…" : "Разрешить") { model.requestPermission(kind) }
                    .buttonStyle(DoppikoButtonStyle()).disabled(requesting)
            }
            Button("macOS") { model.openPermissionSettings(kind) }.buttonStyle(.plain)
                .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.smoke).disabled(requesting)
                .help("Настройки macOS: \(title)")
        }.padding(.vertical, 3)
    }
}

struct APICooldownBanner: View {
    @ObservedObject var model: AppModel
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let deadline = model.apiCooldownUntil, deadline > context.date {
                let seconds = max(1, Int(min(2_147_483_647, ceil(deadline.timeIntervalSince(context.date)))))
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "clock").font(.system(size: 12))
                    Text("Лимит OpenAI. Повторить через \(seconds / 60):\(String(format: "%02d", seconds % 60)).")
                        .monospacedDigit().fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Link("Лимиты", destination: URL(string: "https://platform.openai.com/settings/organization/limits")!)
                }.font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.secondary).padding(.vertical, 12)
            }
        }
    }
}

struct LiveTaskStatus: View {
    @ObservedObject var model: AppModel
    var showCooldown = true
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showCooldown { APICooldownBanner(model: model) }
            if model.isBusy {
                HStack(spacing: 9) {
                    ProgressView().controlSize(.mini)
                    Text(model.taskDetail.isEmpty ? model.statusText : model.taskDetail)
                        .font(DoppikoTheme.font(12)).fixedSize(horizontal: false, vertical: true)
                }.foregroundStyle(DoppikoTheme.secondary)
            }
            if !model.transcriptPreview.isEmpty {
                Text(model.transcriptPreview).font(DoppikoTheme.font(13))
                    .foregroundStyle(DoppikoTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let approval = model.pendingApproval {
                VStack(alignment: .leading, spacing: 12) {
                    Text(approval).font(DoppikoTheme.font(13)).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("Разрешить") { model.approvePendingAction() }.buttonStyle(DoppikoButtonStyle(primary: true))
                        Button("Отмена") { model.rejectPendingAction() }.buttonStyle(DoppikoButtonStyle())
                    }
                }.padding(.vertical, 8)
            }
            if let error = model.lastError {
                Text(error).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.vertical, 5)
            }
        }
    }
}
