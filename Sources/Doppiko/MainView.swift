import SwiftUI

struct MainView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var phoneBridge: MacPhoneBridge
    var openConversation: () -> Void
    var showGuide: () -> Void
    var previewVoice: () -> Void
    @State private var historySearch = ""
    @State private var confirmClear = false
    @State private var advanced = false
    @AppStorage("doppiko.sidebar.visible") private var sidebarVisible = true
    @Environment(\.accessibilityReduceTransparency) private var opaqueSidebar

    var body: some View {
        Group {
            if model.showingOnboarding {
                MacIntroduction(model: model)
                    .transition(.opacity)
            } else {
                shell.transition(.opacity)
            }
        }
        .frame(minWidth: 700, minHeight: 520)
        .foregroundStyle(DoppikoTheme.ink).background(WorkspaceBackdrop())
        .preferredColorScheme(.dark).tint(DoppikoTheme.ink)
        .doppikoNeutralControls()
        .environment(\.doppikoMotionScale, model.motionDurationScale)
        .environment(\.doppikoDepthEnabled, model.profile.motion.showDepth && !ProcessInfo.processInfo.isLowPowerModeEnabled)
        .animation(model.reducedMotion ? nil : .easeInOut(duration: 0.22 * model.motionDurationScale), value: model.showingOnboarding)
        .overlay {
            if phoneBridge.pairingPromptVisible {
                PhonePairingCodeCard(model: model, bridge: phoneBridge)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    .zIndex(20)
            }
        }
    }

    private var shell: some View {
        HStack(spacing: 0) {
            if sidebarVisible { sidebar }
            VStack(spacing: 0) {
                header
                APICooldownBanner(model: model).padding(.horizontal, 24)
                if model.page == .home {
                    if emptyChat {
                        Spacer(minLength: 8)
                        VStack(alignment: .leading, spacing: 18) {
                            DoppikoCursorMark(size: 66, active: model.isBusy, reducedMotion: model.reducedMotion)
                            Text(model.ui("How can I help?", "Чем помочь?"))
                                .font(DoppikoTheme.display(38)).tracking(-1.0)
                                .accessibilityAddTraits(.isHeader)
                            ChatComposer(model: model, expandedInput: true)
                            ViewThatFits(in: .horizontal) {
                                HStack { suggestions }
                                VStack(alignment: .leading) { suggestions }
                            }
                            if !model.isKeyConfigured || !model.permissionsReady {
                                Button { model.page = .settings } label: {
                                    Label(!model.isKeyConfigured ? model.ui("Connect OpenAI", "Подключить OpenAI") :
                                        model.ui("Mac access", "Доступ к Mac"), systemImage: !model.isKeyConfigured ? "key" : "lock.open")
                                }.buttonStyle(.plain).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.secondary)
                            }
                            if model.isBusy || model.lastError != nil || model.pendingApproval != nil || !model.transcriptPreview.isEmpty {
                                LiveTaskStatus(model: model, showCooldown: false)
                            }
                        }.frame(maxWidth: 540, alignment: .leading).padding(.horizontal, 36)
                        Spacer(minLength: 32)
                    } else {
                        ChatTranscript(model: model, showCooldown: false) { model.page = .settings }
                        ChatComposer(model: model).padding(.horizontal, 24).padding(.bottom, 20)
                    }
                } else {
                    ScrollView {
                        Group {
                            switch model.page {
                            case .history: history
                            default: settings
                            }
                        }.padding(.horizontal, 25).padding(.top, 12).padding(.bottom, 32)
                         .frame(maxWidth: 680).frame(maxWidth: .infinity)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var suggestions: some View {
        ForEach([model.ui("Explain my screen", "Объясни экран"), model.ui("Compare two items", "Сравни два объекта"), model.ui("Help me draw", "Помоги с рисунком")], id: \.self) { suggestion in
            Button(suggestion) { model.draft = suggestion }
                .buttonStyle(.plain).font(.system(size: 12))
                .padding(.horizontal, 11).padding(.vertical, 8)
                .background(DoppikoTheme.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 3))
        }
    }

    private var emptyChat: Bool { !model.messages.contains { $0.role == .user } }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                DoppikoCursorMark(size: 26, reducedMotion: true)
                Text("Doppiko").font(DoppikoTheme.brand(22)).tracking(-0.6).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Spacer()
            }.padding(.horizontal, 9).padding(.bottom, 20)
            sideRow("square.and.pencil", model.ui("New chat", "Новый чат"), selected: model.page == .home && emptyChat) {
                model.newConversation(showCompanion: false); model.page = .home
            }
            sideRow("clock", model.ui("History", "История"), selected: model.page == .history) { model.page = .history }
            if !model.sessions.isEmpty {
                Text(model.ui("Recent", "Недавние")).font(DoppikoTheme.font(11, weight: .medium))
                    .foregroundStyle(DoppikoTheme.tertiary).padding(.horizontal, 10).padding(.top, 22).padding(.bottom, 4)
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.sessions.prefix(8)) { session in
                            sideRow("bubble.left", session.title, selected: model.page == .home && model.currentConversationID == session.id) {
                                model.openSession(session, showCompanion: false)
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 10)
            sideRow("slider.horizontal.3", model.ui("Settings", "Настройки"), selected: model.page == .settings) { model.page = .settings }
        }
        .padding(.horizontal, 10).padding(.top, 23).padding(.bottom, 16)
        .frame(width: 166).frame(maxHeight: .infinity)
        .background { if opaqueSidebar { DoppikoTheme.sidebar } else { Rectangle().fill(.thinMaterial).overlay(DoppikoTheme.sidebar.opacity(0.85)) } }
        .overlay(alignment: .trailing) { Rectangle().fill(.black.opacity(0.25)).frame(width: 1) }
    }

    private func sideRow(_ symbol: String, _ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Group { if let icon = DoppikoIcon.control(named: symbol) { DeskGlyph(role: icon).frame(width: 15, height: 15) } else { Image(systemName: symbol) } }.font(.system(size: 13, weight: .regular)).frame(width: 18)
                Text(label).font(DoppikoTheme.font(12, weight: selected ? .medium : .regular)).lineLimit(1)
                Spacer(minLength: 0)
            }.padding(.horizontal, 9).frame(height: 33)
             .foregroundStyle(selected ? DoppikoTheme.ink : DoppikoTheme.secondary)
             .background(DoppikoTheme.ink.opacity(selected ? 0.085 : 0), in: RoundedRectangle(cornerRadius: 7))
             .contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
         .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var title: String {
        switch model.page {
        case .home: return model.sessions.first { $0.id == model.currentConversationID }?.title ?? ""
        case .history: return model.ui("History", "История")
        case .settings: return model.ui("Settings", "Настройки")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            IconButton(symbol: "sidebar.left", label: model.ui("Toggle sidebar", "Показать или скрыть боковую панель"), size: 30) {
                withAnimation(model.reducedMotion ? nil : .easeInOut(duration: 0.17)) { sidebarVisible.toggle() }
            }
            Text(title).font(DoppikoTheme.font(13, weight: .medium)).lineLimit(1)
            Spacer()
            IconButton(symbol: DoppikoIcon.expand.systemName, label: model.ui("Compact view", "Компактное окно"), size: 30, action: openConversation)
            if !sidebarVisible {
                IconButton(symbol: "square.and.pencil", label: model.ui("New chat", "Новый чат"), size: 30) { model.newConversation(showCompanion: false); model.page = .home }
            }
        }.padding(.horizontal, 16).padding(.vertical, 9)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 22) {
            TextField(model.ui("Search", "Поиск"), text: $historySearch)
                .textFieldStyle(.plain).font(DoppikoTheme.font(13)).padding(13)
                .background(WorkspaceGlass(radius: 15))
            if model.sessions.isEmpty {
                VStack(spacing: 12) {
                    DoppikoSymbol(.history, size: 28, weight: .light)
                    Text(model.ui("Your chats will appear here.", "Здесь появятся ваши чаты."))
                        .font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.muted)
                }.frame(maxWidth: .infinity).padding(.vertical, 55)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(model.sessions.filter { historySearch.isEmpty || $0.title.localizedCaseInsensitiveContains(historySearch) }) { session in
                        HStack(spacing: 15) {
                            Button { model.openSession(session, showCompanion: false) } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(session.title).font(DoppikoTheme.font(14)).lineLimit(1)
                                    Text(session.date, style: .date).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                            }.buttonStyle(.plain)
                            IconButton(symbol: DoppikoIcon.trash.systemName, label: model.ui("Delete chat", "Удалить чат"), size: 28) { model.deleteSession(session) }
                        }
                    }
                }
            }
            if !model.sessions.isEmpty {
                HStack {
                    Text(model.ui("Stored on this Mac", "Хранятся на этом Mac")).foregroundStyle(DoppikoTheme.tertiary)
                    Spacer()
                    Button(model.ui("Clear", "Очистить")) { confirmClear = true }.buttonStyle(.plain)
                }.font(DoppikoTheme.font(11))
                .confirmationDialog(model.ui("Delete chat history?", "Удалить историю чатов?"), isPresented: $confirmClear) {
                    Button(model.ui("Delete", "Удалить"), role: .destructive) { model.clearHistory() }
                    Button(model.ui("Cancel", "Отмена"), role: .cancel) { }
                }
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            ProfileSettingsView(profile: $model.profile, isKeyConfigured: model.isKeyConfigured,
                isPreviewingVoice: model.isPreviewingVoice, onPreviewVoice: previewVoice, onReplaySetup: showGuide)
                .padding(20).background(WorkspaceGlass(radius: 21))
                .disabled(model.isBusy)
            section(model.ui("Memory", "Память")) {
                VStack(alignment: .leading, spacing: 10) {
                    if model.savedAssistantNotes.isEmpty {
                        Text(model.ui("Say “remember that…” to save a detail for future chats.",
                                      "Скажите «запомни, что…», чтобы сохранить деталь для будущих чатов."))
                            .foregroundStyle(DoppikoTheme.secondary)
                    }
                    ForEach(model.savedAssistantNotes) { note in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(note.label).fontWeight(.medium)
                                Text(note.detail).foregroundStyle(DoppikoTheme.secondary)
                            }
                            Spacer()
                            Button { model.removeAssistantNote(note.label) } label: {
                                Image(systemName: "trash")
                            }.buttonStyle(.plain)
                             .accessibilityLabel(model.ui("Remove note", "Удалить заметку"))
                             .disabled(model.isBusy)
                        }
                    }
                    Button(model.ui("Delete local face profiles", "Удалить локальные профили лиц")) {
                        model.clearLocalFaceProfiles()
                    }.disabled(model.isBusy)
                }.font(DoppikoTheme.font(13))
            }
            section(model.ui("Mac access", "Доступ к Mac")) { PermissionSetupView(model: model) }
            section(model.ui("iPhone companion", "Подключение iPhone")) {
                VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(phoneBridge.isRunning ? model.ui("Ready on this network", "Готов в этой сети") : model.ui("Starting local connection…", "Запускаю локальное подключение…"))
                            .font(DoppikoTheme.font(12, weight: .medium))
                        Text(model.ui("Connect from your iPhone to start secure pairing.", "Нажмите «Подключить» на iPhone, чтобы начать безопасное сопряжение."))
                            .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
                    }
                    Spacer()
                    Image(systemName: "iphone.and.arrow.forward").font(.system(size: 16)).foregroundStyle(DoppikoTheme.muted)
                }
                if let port = phoneBridge.port {
                    ForEach(phoneBridge.localAddresses, id: \.self) { address in
                        Text("\(address):\(port)")
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                } else {
                    Button(model.ui("Restart connection", "Перезапустить подключение")) {
                        phoneBridge.stop()
                        phoneBridge.start()
                    }
                }
                }
            }
            if phoneBridge.hasTrustedController {
                Button(model.ui("Revoke trusted iPhone control", "Отозвать управление с iPhone"), role: .destructive) {
                    phoneBridge.forgetTrustedController()
                }
            }
            section("OpenAI") { keySettings }
            section(model.ui("Interaction", "Управление")) {
                VStack(spacing: 18) {
                    setting(model.ui("Screen context", "Контекст экрана"), icon: .screen, value: $model.screenEnabled)
                    setting(model.ui("Computer actions", "Управление Mac"), icon: .computer, value: $model.computerEnabled)
                    setting(model.ui("Web search", "Поиск в интернете"), icon: .search, value: $model.webSearchEnabled)
                    setting(model.ui("Spoken replies", "Озвучка ответов"), icon: .sound, value: $model.soundEnabled)
                    setting(model.ui("Keep on top", "Поверх окон"), icon: .computer, value: $model.alwaysOnTop)
                }
            }
            section(model.ui("Camera", "Камера")) {
                Text(model.ui("When the preview is open, a request to analyze the camera sends one enhanced frame to OpenAI. Close the preview to stop camera access.",
                              "Когда предпросмотр открыт, по запросу на анализ в OpenAI отправляется один улучшенный кадр. Чтобы прекратить доступ к камере, закройте предпросмотр."))
                    .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.secondary)
            }
            section(model.ui("Voice input", "Голосовой ввод")) {
                VStack(alignment: .leading, spacing: 16) {
                    setting(model.ui("Keyboard shortcuts", "Горячие клавиши"), icon: .shortcut, value: $model.shortcutEnabled)
                    HStack(spacing: 12) {
                        DoppikoSymbol(.microphone, size: 14).foregroundStyle(DoppikoTheme.muted).frame(width: 19)
                        Text(model.ui("Hold to talk", "Удерживать для записи")).font(DoppikoTheme.font(12))
                        Spacer()
                        Picker(model.ui("Voice shortcut", "Сочетание для записи"), selection: $model.activationChord) {
                            ForEach(ActivationChord.allCases) { chord in Text(chord.displayName).tag(chord) }
                        }.labelsHidden().pickerStyle(.menu).fixedSize().disabled(model.isBusy)
                            .accessibilityIdentifier("settings.activation-chord")
                    }
                    setting(model.ui("Launch when closed", "Запускать закрытое приложение"), icon: .expand, value: $model.launchWhenClosedEnabled)
                        .disabled(!model.shortcutEnabled)
                    Text(model.ui("Hold the shortcut to record. Release to send.", "Удерживайте сочетание клавиш для записи. Отпустите, чтобы отправить."))
                        .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 9) {
                        setting(model.ui("Say Doppiko", "Сказать «Доппико»"), icon: .microphone, value: $model.wakeWordEnabled)
                            .accessibilityIdentifier("settings.wake-word")
                        HStack(spacing: 12) {
                            Text(model.runtimeCopy(model.wakeWordStatus))
                                .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                                .lineLimit(1).truncationMode(.tail)
                                .help(model.runtimeCopy(model.wakeWordStatus))
                                .accessibilityIdentifier("settings.wake-word-status")
                            Spacer(minLength: 0)
                            if model.wakeWordEnabled {
                                Button(model.ui("Retry", "Повторить"), action: model.retryVoiceActivation)
                                    .buttonStyle(.plain).font(DoppikoTheme.font(11, weight: .medium))
                                    .fixedSize()
                                    .disabled(model.isBusy)
                                    .accessibilityIdentifier("settings.wake-word-retry")
                            }
                        }
                        if model.wakeWordEnabled {
                            Text(model.ui("Detection runs on this Mac. During a task you can interrupt by voice. Command audio goes to OpenAI.", "Распознавание идёт на Mac. Во время задачи можно перебить помощника голосом. Запись уточнения отправляется в OpenAI."))
                                .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            AICursorSettingsView(preferences: $model.cursorPreferences, language: model.profile.language)
                .padding(20).background(WorkspaceGlass(radius: 21))
            section(model.ui("Usage", "Расходы")) {
                HStack {
                    Text(String(format: "≈ $%.3f", model.spentUSD)).font(DoppikoTheme.font(17, weight: .medium))
                    Spacer()
                    Text(model.spendingLimitsEnabled ? model.ui("Budget", "Бюджет") + String(format: " $%.2f", model.budgetLimitUSD) : model.ui("No local limit", "Без локального лимита"))
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                }
                Toggle(model.ui("Limit spending in Doppiko", "Ограничивать расходы в Doppiko"), isOn: Binding(get: { model.spendingLimitsEnabled }, set: model.setSpendingLimitsEnabled))
                Text(model.ui("Local estimate, not your OpenAI balance.", "Локальная оценка, не баланс OpenAI."))
                    .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
            }
            DisclosureGroup(model.ui("Advanced", "Дополнительно"), isExpanded: $advanced) {
                VStack(spacing: 18) {
                    setting(model.ui("Decisions routing", "Маршрутизация Decisions"), icon: .computer, value: $model.decisionsEnabled)
                    Text(model.ui("Adds an API request. Off for speed.", "Добавляет запрос API. Для скорости выключено."))
                        .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
                    Text("Option + Space · " + model.ui("Open Doppiko", "Открыть Doppiko") + "    Escape · " + model.ui("Stop", "Остановить"))
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                }.padding(.top, 16)
            }.font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
            if let error = model.lastError {
                Text(model.runtimeCopy(error)).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted).textSelection(.enabled)
            }
            Text("Doppiko " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"))
                .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
        }
    }

    private var keySettings: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                DoppikoSymbol(.key, size: 14)
                Text(OpenAIModels.displayName).font(DoppikoTheme.font(13, weight: .medium))
                Spacer()
                if model.isKeyConfigured { DoppikoSymbol(.check, size: 12).foregroundStyle(DoppikoTheme.muted) }
            }
            SecureField(model.isKeyConfigured ? model.ui("Replace API key", "Заменить ключ API") : model.ui("API key", "Ключ API"), text: $model.apiKeyDraft)
                .textFieldStyle(.plain).font(DoppikoTheme.font(13)).padding(13)
                .background(DoppikoTheme.ink.opacity(0.045), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .onSubmit { model.saveAPIKey() }
            HStack(spacing: 14) {
                Button(model.ui("Save", "Сохранить")) { model.saveAPIKey() }.buttonStyle(DoppikoButtonStyle(primary: true)).disabled(model.apiKeyDraft.isEmpty)
                Button(model.ui("Check connection", "Проверить связь")) { model.testConnection() }.buttonStyle(.plain).disabled(!model.isKeyConfigured || model.isBusy)
                Spacer()
                if model.isKeyConfigured {
                    Button(model.ui("Remove", "Удалить")) { model.removeAPIKey() }.buttonStyle(.plain).foregroundStyle(DoppikoTheme.muted)
                }
            }.font(DoppikoTheme.font(11))
            Text(model.ui("Keychain storage · Voice and chosen screen context use OpenAI.", "Ключ в Keychain · Голос и выбранный контекст обрабатывает OpenAI."))
                .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(title).font(DoppikoTheme.font(12, weight: .medium)).foregroundStyle(DoppikoTheme.muted)
            content()
        }.padding(20).background(WorkspaceGlass(radius: 21))
    }
    private func setting(_ title: String, icon: DoppikoIcon, value: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            DoppikoSymbol(icon, size: 14).foregroundStyle(DoppikoTheme.muted).frame(width: 19)
            Text(title).font(DoppikoTheme.font(12))
            Spacer()
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

private struct PhonePairingCodeCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var bridge: MacPhoneBridge
    @State private var appeared = false
    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 18) {
                ZStack {
                    Circle().stroke(.white.opacity(0.08), lineWidth: 1).frame(width: 54, height: 54)
                    Image(systemName: "iphone.and.arrow.forward").font(.system(size: 21, weight: .regular))
                }.foregroundStyle(DoppikoTheme.ink.opacity(0.9))
                VStack(spacing: 6) {
                    Text(model.ui("Connect iPhone", "Подключение iPhone")).font(DoppikoTheme.font(18, weight: .medium))
                    Text(model.ui("Enter this code on your phone. It expires in 90 seconds.", "Введите этот код на iPhone. Он истечёт через 90 секунд."))
                        .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.secondary)
                        .multilineTextAlignment(.center)
                }
                Text(bridge.pairingCode)
                    .font(.system(size: 38, weight: .medium, design: .rounded).monospacedDigit())
                    .tracking(8).contentTransition(.numericText())
                    .scaleEffect(appeared ? 1 : 0.94).opacity(appeared ? 1 : 0.5)
                    .animation(.spring(response: 0.55, dampingFraction: 0.76).repeatForever(autoreverses: true), value: appeared)
                ProgressView(value: Double(bridge.pairingSecondsRemaining), total: 90)
                    .tint(DoppikoTheme.ink.opacity(0.8)).frame(width: 220)
                Text("\(bridge.pairingSecondsRemaining)s")
                    .font(DoppikoTheme.font(11, weight: .medium).monospacedDigit()).foregroundStyle(DoppikoTheme.muted)
                Button(model.ui("Cancel", "Отмена")) { withAnimation(.easeOut(duration: 0.2)) { bridge.endPairingPrompt() } }
                    .buttonStyle(.plain).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.secondary)
            }
            .padding(30).frame(width: 370)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.8))
            .onAppear { appeared = true }
        }
    }
}

struct PermissionSetupView: View {
    @ObservedObject var model: AppModel
    private var requesting: Bool { model.requestingPermission != nil }
    var body: some View {
        VStack(spacing: 16) {
            permissionRow(model.ui("Microphone", "Микрофон"), icon: .microphone, kind: "microphone", granted: model.microphoneGranted)
            permissionRow(model.ui("Screen", "Экран"), icon: .screen, kind: "screen", granted: model.screenGranted)
            permissionRow(model.ui("Accessibility", "Универсальный доступ"), icon: .computer, kind: "accessibility", granted: model.accessibilityGranted)
            if model.permissionRestartNeeded {
                HStack {
                    Text(model.ui("Restart to apply screen access.", "Перезапустите для доступа к экрану."))
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                    Spacer()
                    Button(model.ui("Restart", "Перезапустить")) { model.restartApplication() }.buttonStyle(DoppikoButtonStyle())
                }
            }
        }
    }
    private func permissionRow(_ title: String, icon: DoppikoIcon, kind: String, granted: Bool) -> some View {
        HStack(spacing: 12) {
            DoppikoSymbol(icon, size: 14).foregroundStyle(DoppikoTheme.muted).frame(width: 19)
            Text(title).font(DoppikoTheme.font(12))
            Spacer()
            if granted {
                DoppikoSymbol(.check, size: 12).foregroundStyle(DoppikoTheme.muted)
                    .accessibilityLabel(model.ui("Allowed", "Разрешено"))
            } else {
                Button(model.requestingPermission == kind ? model.ui("Waiting", "Ожидание") : model.ui("Allow", "Разрешить")) { model.requestPermission(kind) }
                    .buttonStyle(DoppikoButtonStyle()).disabled(requesting)
            }
            IconButton(symbol: DoppikoIcon.externalLink.systemName, label: model.ui("macOS settings", "Настройки macOS"), size: 24) { model.openPermissionSettings(kind) }.disabled(requesting)
        }
    }
}

struct APICooldownBanner: View {
    @ObservedObject var model: AppModel
    var body: some View {
        // No timeline exists when there is no actual cooldown.
        if let deadline = model.apiCooldownUntil, deadline > Date() {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if deadline > context.date {
                    let seconds = max(1, Int(min(2_147_483_647, ceil(deadline.timeIntervalSince(context.date)))))
                    HStack(spacing: 10) {
                        DoppikoSymbol(.history, size: 12)
                        Text(model.ui("OpenAI cooldown", "Ограничение OpenAI") + String(format: " · %d:%02d", seconds / 60, seconds % 60)).monospacedDigit()
                        Spacer()
                        Link(model.ui("Limits", "Лимиты"), destination: URL(string: "https://platform.openai.com/settings/organization/limits")!)
                    }.font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted).padding(.vertical, 10)
                }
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
                    if model.reducedMotion { DoppikoSymbol(.motion, size: 12) }
                    else { ProgressView().controlSize(.mini) }
                    ShiningLabel(title: model.statusText, active: !model.reducedMotion).font(DoppikoTheme.font(12))
                }.foregroundStyle(DoppikoTheme.muted).transition(.opacity)
            }
            if !model.actionLog.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(model.actionLog.suffix(4).enumerated()), id: \.offset) { _, action in
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Circle().fill(DoppikoTheme.muted.opacity(0.7)).frame(width: 3, height: 3)
                            Text(action).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.secondary)
                                .lineLimit(1).truncationMode(.tail)
                        }
                    }
                }.transition(.opacity)
            }
            if !model.transcriptPreview.isEmpty {
                Text(model.transcriptPreview).font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let approval = model.pendingApproval {
                VStack(alignment: .leading, spacing: 12) {
                    Text(approval).font(DoppikoTheme.font(13)).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button(model.ui("Allow", "Разрешить")) { model.approvePendingAction() }.buttonStyle(DoppikoButtonStyle(primary: true))
                        Button(model.ui("Cancel", "Отмена")) { model.rejectPendingAction() }.buttonStyle(DoppikoButtonStyle())
                    }
                }.padding(.vertical, 8)
            }
            if let error = model.lastError {
                Text(model.runtimeCopy(error)).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(model.reducedMotion ? nil : .easeInOut(duration: 0.18 * model.motionDurationScale), value: model.mode)
        .animation(model.reducedMotion ? nil : .easeOut(duration: 0.12 * model.motionDurationScale), value: model.actionLog)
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
