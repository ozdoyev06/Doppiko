import SwiftUI

struct SetupPermissions: Equatable {
    var microphone = false
    var screen = false
    var accessibility = false
    var requesting: String? = nil
    var restartNeeded = false
    var ready: Bool { microphone && screen && accessibility }
    var grantedCount: Int { [microphone, screen, accessibility].filter { $0 }.count }
}

enum OnboardingStep: Int, CaseIterable, Identifiable {
    case welcome, profile, motion, connect, voice, ready
    var id: Int { rawValue }
}

/// A first-run flow with explicit side-effect callbacks. Rendering or moving
/// between steps never calls OpenAI, requests access or opens an audio device.
struct OnboardingView: View {
    @Binding var profile: DoppikoUserProfile
    @Binding var apiKey: String
    var isKeyConfigured: Bool
    var activationChord: ActivationChord
    var permissions: SetupPermissions
    var isPreviewingVoice: Bool
    var error: String?
    var onSaveKey: () -> Void
    var onPermission: (String) -> Void
    var onPreviewVoice: () -> Void
    var onRestart: (() -> Void)?
    var onComplete: () -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @State private var step: OnboardingStep
    @State private var hoveredPreview = false
    @State private var previewShift = false
    @State private var appeared = false
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @FocusState private var nameFocused: Bool

    init(profile: Binding<DoppikoUserProfile>, apiKey: Binding<String>, isKeyConfigured: Bool,
         activationChord: ActivationChord = .controlOption,
         permissions: SetupPermissions = .init(), isPreviewingVoice: Bool = false, error: String? = nil,
         initialStep: OnboardingStep = .welcome,
         onSaveKey: @escaping () -> Void, onPermission: @escaping (String) -> Void,
         onPreviewVoice: @escaping () -> Void, onRestart: (() -> Void)? = nil,
         onComplete: @escaping () -> Void) {
        _profile = profile; _apiKey = apiKey
        self.isKeyConfigured = isKeyConfigured; self.permissions = permissions
        self.activationChord = activationChord
        self.isPreviewingVoice = isPreviewingVoice; self.error = error
        self.onSaveKey = onSaveKey; self.onPermission = onPermission
        self.onPreviewVoice = onPreviewVoice; self.onRestart = onRestart; self.onComplete = onComplete
        _step = State(initialValue: initialStep)
    }

    private var language: AppLanguage { profile.language }
    private var reduced: Bool { systemReducedMotion || profile.motion.reducesMotion }
    private var motion: Animation? {
        reduced ? nil : .spring(response: 0.48 * profile.motion.effectiveDurationScale(reduceMotion: reduced, lowPowerMode: lowPowerMode), dampingFraction: 0.88)
    }
    private func t(_ en: String, _ ru: String) -> String { language.text(en, ru) }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                stepContent
                    .frame(maxWidth: 580, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 30).padding(.vertical, 24)
                    .id(step)
                    .transition(reduced ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: 16)),
                        removal: .opacity.combined(with: .offset(x: -12))))
            }.scrollIndicators(.hidden)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(DoppikoTheme.ink)
        .background(WorkspaceBackdrop())
        .preferredColorScheme(.dark).tint(DoppikoTheme.accent)
        .doppikoNeutralControls()
        .environment(\.doppikoDepthEnabled, profile.motion.showDepth && !lowPowerMode)
        .animation(motion, value: step)
        .animation(motion, value: profile.motion)
        .onChange(of: profile.displayName) { _, value in
            let clean = DoppikoUserProfile.cleanEditingName(value)
            if clean != value { profile.displayName = clean }
        }
        .onAppear { withAnimation(motion) { appeared = true } }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            DoppikoCursorMark(size: 23, reducedMotion: reduced)
            Text("Doppiko").font(DoppikoTheme.font(15, weight: .medium))
            Spacer()
            Text(String(format: "%02d / %02d", step.rawValue + 1, OnboardingStep.allCases.count))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(DoppikoTheme.tertiary)
                .accessibilityLabel(t("Setup step \(step.rawValue + 1) of 6", "Шаг \(step.rawValue + 1) из 6"))
        }
        .padding(.horizontal, 30).padding(.top, 28).padding(.bottom, 6)
    }

    @ViewBuilder private var stepContent: some View {
        switch step {
        case .welcome: welcome
        case .profile: profileStep
        case .motion: motionStep
        case .connect: connectStep
        case .voice: voiceStep
        case .ready: readyStep
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Spacer()
                DoppikoCursorMark(size: 98, reducedMotion: reduced)
                    .padding(32)
                    .background(WorkspaceGlass(radius: 38, polished: true))
                    .scaleEffect(appeared ? 1 : 0.86)
                    .rotation3DEffect(.degrees(!reduced && profile.motion.showDepth && hoveredPreview ? -9 : 0), axis: (x: 0.3, y: 1, z: 0))
                    .onHover { hoveredPreview = $0 }
                    .animation(motion, value: hoveredPreview)
                Spacer()
            }.padding(.vertical, 12)
            Text(t("Set up Doppiko", "Настроить Doppiko")).font(DoppikoTheme.display(28))
                .frame(maxWidth: .infinity)

        }
    }

    private var profileStep: some View {
        VStack(alignment: .leading, spacing: 28) {
            title(t("Make it yours.", "По-вашему."), t("Start with the essentials.", "Начнём с главного."))
            VStack(alignment: .leading, spacing: 12) {
                Text(t("Language", "Язык")).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                HStack(spacing: 10) {
                    ForEach(AppLanguage.allCases) { item in
                        choice(item.nativeName, selected: profile.language == item) { profile.language = item }
                            .accessibilityIdentifier("setup.language.\(item.rawValue)")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                Text(t("What should I call you?", "Как к вам обращаться?"))
                    .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                TextField(t("Your name · optional", "Ваше имя · необязательно"), text: $profile.displayName)
                    .textFieldStyle(.plain).font(DoppikoTheme.font(18))
                    .padding(16).background(DoppikoTheme.ink.opacity(0.045), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .focused($nameFocused).accessibilityIdentifier("setup.name")
                    .onSubmit { next() }
            }
        }
    }

    private var motionStep: some View {
        VStack(alignment: .leading, spacing: 22) {
            title(t("Find your rhythm.", "Свой ритм."), t("Motion that feels right.", "Движение, которое вам подходит."))
            HStack(spacing: 9) {
                ForEach(MotionQuality.allCases) { quality in
                    Button {
                        profile.motion = quality
                        withAnimation(motion) { previewShift.toggle() }
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: quality == .minimal ? "circle" : quality == .balanced ? "circle.lefthalf.filled" : "circle.inset.filled")
                                .font(.system(size: 19, weight: .light))
                            Text(quality.title(in: language)).font(DoppikoTheme.font(13, weight: .medium))
                            Text(quality.subtitle(in: language)).font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        .background(DoppikoTheme.ink.opacity(profile.motion == quality ? 0.12 : 0.035), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }.buttonStyle(.plain).accessibilityIdentifier("setup.motion.\(quality.rawValue)")
                    .accessibilityAddTraits(profile.motion == quality ? .isSelected : [])
                }
            }
            HStack {
                DoppikoCursorMark(size: 31, active: hoveredPreview, reducedMotion: reduced)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Doppiko").font(DoppikoTheme.font(13, weight: .medium))
                    Text(t("A small move. A softer landing.", "Лёгкое движение. Мягкая остановка."))
                        .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                }
                Spacer()
                Button { withAnimation(motion) { previewShift.toggle() } } label: {
                    Image(systemName: "play.fill").font(.system(size: 10)).frame(width: 30, height: 30)
                }.buttonStyle(.plain).accessibilityLabel(t("Preview motion", "Показать движение"))
            }
            .padding(21).background(DoppikoTheme.sidebar, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .offset(x: !reduced && previewShift ? 8 : 0)
            .scaleEffect(!reduced && hoveredPreview ? 1.015 : 1)
            .rotation3DEffect(.degrees(!reduced && profile.motion.showDepth && (hoveredPreview || previewShift) ? -5 : 0), axis: (x: 0.6, y: 1, z: 0), perspective: 0.45)
            .onHover { hovering in withAnimation(motion) { hoveredPreview = hovering } }
            if systemReducedMotion {
                Text(t("macOS Reduce Motion is respected.", "Учтена настройка macOS «Уменьшить движение»."))
                    .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
            } else if lowPowerMode {
                Text(t("Low Power Mode reduces motion.", "Режим энергосбережения сокращает движение."))
                    .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
            }
        }
    }

    private var connectStep: some View {
        VStack(alignment: .leading, spacing: 22) {
            title(t("Connect when ready.", "Подключение."), t("You stay in control.", "Всё под вашим контролем."))
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("OpenAI").font(DoppikoTheme.font(15, weight: .medium))
                    Spacer()
                    if isKeyConfigured { Image(systemName: "checkmark").accessibilityLabel(t("Connected", "Подключено")) }
                }
                if !isKeyConfigured {
                    SecureField(t("API key", "Ключ API"), text: $apiKey)
                        .textFieldStyle(.plain).font(DoppikoTheme.font(13))
                        .padding(14).background(DoppikoTheme.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .privacySensitive().accessibilityIdentifier("setup.api-key")
                        .onSubmit { if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { onSaveKey() } }
                    Button(t("Save key", "Сохранить ключ"), action: onSaveKey)
                        .buttonStyle(DoppikoButtonStyle(primary: true))
                        .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Text(t("Saved in Keychain. Requests use your OpenAI balance.", "Ключ — в Keychain. Запросы расходуют ваш баланс OpenAI."))
                    .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
            }.padding(20).background(DoppikoTheme.ink.opacity(0.035), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            VStack(spacing: 15) {
                permission(t("Microphone", "Микрофон"), symbol: "mic", kind: "microphone", granted: permissions.microphone)
                permission(t("Screen", "Экран"), symbol: "rectangle.on.rectangle", kind: "screen", granted: permissions.screen)
                permission(t("Mac control", "Управление Mac"), symbol: "cursorarrow.motionlines", kind: "accessibility", granted: permissions.accessibility)
            }.padding(.horizontal, 2)
            if permissions.restartNeeded, let onRestart {
                Button(t("Restart to apply access", "Перезапустить для применения доступа"), action: onRestart)
                    .buttonStyle(DoppikoButtonStyle())
            }
            if let error, !error.isEmpty {
                Text(error).font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }

    private var voiceStep: some View {
        VStack(alignment: .leading, spacing: 23) {
            title(t("A voice for Doppiko.", "Голос Doppiko."), t("Pick one. Change it anytime.", "Выберите. Позже можно изменить."))
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 9) {
                ForEach(DoppikoVoiceOption.all) { voice in
                    choice(voice.title, selected: profile.voice == voice.id) { profile.voice = voice.id }
                        .accessibilityIdentifier("setup.voice.\(voice.id)")
                }
            }.disabled(isPreviewingVoice)
            HStack(spacing: 12) {
                Button(action: onPreviewVoice) {
                    Label(t("Listen", "Послушать"), systemImage: isPreviewingVoice ? "waveform" : "play.fill")
                }.buttonStyle(DoppikoButtonStyle())
                    .disabled(!isKeyConfigured || isPreviewingVoice)
                    .accessibilityIdentifier("setup.voice-preview")
                VStack(alignment: .leading, spacing: 3) {
                    Text(t("AI-generated voice", "Голос создан ИИ")).font(DoppikoTheme.font(11))
                    Text(isKeyConfigured ? t("Preview uses your OpenAI balance.", "Прослушивание расходует баланс OpenAI.") : t("Connect OpenAI to preview.", "Для прослушивания подключите OpenAI."))
                        .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
                }
            }
        }
    }

    private var readyStep: some View {
        VStack(alignment: .leading, spacing: 24) {
            DoppikoCursorMark(size: 68, reducedMotion: reduced).padding(.vertical, 12)
            title(profile.displayName.isEmpty ? t("All yours.", "Всё готово.") : t("Ready, \(profile.displayName)?", "Готовы, \(profile.displayName)?"),
                  t("A quiet place at the top of your screen.", "Рядом, у верхнего края экрана."))
            VStack(spacing: 14) {
                shortcut(activationChord.displayName, t("Hold to talk", "Удерживайте, чтобы говорить"))
                shortcut("Option + Space", t("Open Doppiko", "Открыть Doppiko"))
                shortcut("Esc", t("Stop a task", "Остановить задачу"))
            }
            Text(t("Move to the top edge to open. Move away to tuck it back.", "Наведите курсор на верхний край, чтобы открыть. Уведите — окно свернётся."))
                .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            if !isKeyConfigured || !permissions.ready {
                Text(t("Finish connecting anytime in Settings.", "Подключение можно завершить в настройках."))
                    .font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 18) {
            if step != .welcome {
                Button { previous() } label: { Image(systemName: "arrow.left").frame(width: 28, height: 30) }
                    .buttonStyle(.plain).foregroundStyle(DoppikoTheme.muted)
                    .accessibilityLabel(t("Back", "Назад")).accessibilityIdentifier("setup.back")
            }
            HStack(spacing: 5) {
                ForEach(OnboardingStep.allCases) { item in
                    Capsule().fill(DoppikoTheme.ink.opacity(item == step ? 0.85 : 0.15))
                        .frame(width: item == step ? 17 : 5, height: 5)
                }
            }.accessibilityHidden(true)
            Spacer()
            if step == .welcome && isKeyConfigured && permissions.ready {
                Button(t("Keep current setup", "Оставить текущие настройки")) {
                    profile = profile.normalized
                    profile.hasCompletedSetup = true
                    onComplete()
                }.buttonStyle(.plain).font(DoppikoTheme.font(11))
                    .foregroundStyle(DoppikoTheme.muted)
                    .accessibilityIdentifier("setup.keep-current")
            }
            if step == .connect && (!isKeyConfigured || !permissions.ready) {
                Button(t("Later", "Позже")) { next() }.buttonStyle(.plain)
                    .font(DoppikoTheme.font(12)).foregroundStyle(DoppikoTheme.muted)
                    .accessibilityIdentifier("setup.skip-connection")
            }
            Button { next() } label: {
                HStack(spacing: 12) {
                    Text(step == .welcome ? t("Set up Doppiko", "Настроить Doppiko") : step == .ready ? t("Open Doppiko", "Открыть Doppiko") : t("Continue", "Далее"))
                    Image(systemName: "arrow.right").font(.system(size: 11, weight: .medium))
                }
            }.buttonStyle(DoppikoButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier(step == .ready ? "setup.complete" : "setup.next")
        }.padding(.horizontal, 30).padding(.top, 12).padding(.bottom, 26)
    }

    private func next() {
        nameFocused = false
        profile = profile.normalized
        if step == .ready {
            profile.hasCompletedSetup = true
            onComplete()
        } else if let next = OnboardingStep(rawValue: step.rawValue + 1) {
            withAnimation(motion) { step = next; hoveredPreview = false; previewShift = false }
        }
    }
    private func previous() {
        nameFocused = false
        if let previous = OnboardingStep(rawValue: step.rawValue - 1) {
            withAnimation(motion) { step = previous; hoveredPreview = false }
        }
    }

    private func title(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(DoppikoTheme.display(36)).tracking(-1.15).lineLimit(2)
            Text(subtitle).font(DoppikoTheme.font(14)).foregroundStyle(DoppikoTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).font(DoppikoTheme.font(13, weight: .medium))
                Spacer(minLength: 12)
                Image(systemName: selected ? "checkmark" : "circle").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selected ? DoppikoTheme.ink : DoppikoTheme.tertiary)
            }.padding(.horizontal, 15).padding(.vertical, 14)
                .background(DoppikoTheme.ink.opacity(selected ? 0.115 : 0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    private func permission(_ title: String, symbol: String, kind: String, granted: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 15, weight: .light)).frame(width: 20)
            Text(title).font(DoppikoTheme.font(13))
            Spacer()
            if granted {
                Image(systemName: "checkmark").font(.system(size: 11)).foregroundStyle(DoppikoTheme.muted)
                    .accessibilityLabel(t("Allowed", "Разрешено"))
            } else {
                Button(permissions.requesting == kind ? t("Waiting…", "Ожидание…") : t("Allow", "Разрешить")) { onPermission(kind) }
                    .buttonStyle(DoppikoButtonStyle()).disabled(permissions.requesting != nil)
                    .accessibilityIdentifier("setup.permission.\(kind)")
            }
        }
    }
    private func shortcut(_ keys: String, _ label: String) -> some View {
        HStack {
            Text(keys).font(DoppikoTheme.font(12, weight: .medium)).lineLimit(1)
                .frame(width: 180, alignment: .leading)
            Text(label).font(DoppikoTheme.font(13)).foregroundStyle(DoppikoTheme.muted)
            Spacer()
        }
    }
}

struct MacIntroduction: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    @State private var editingKey = false
    @FocusState private var keyFocused: Bool

    private var labels: [(title: String, detail: String, icon: String)] {
        [
            (model.ui("Welcome to Doppiko", "Добро пожаловать в Doppiko"),
             model.ui("Your assistant on iPhone and Mac.", "Ваш помощник на iPhone и Mac."), "bubble.left.and.bubble.right"),
            (model.ui("Chat or speak", "Пишите или говорите"),
             model.ui("Use the microphone or hold \(model.activationChord.displayName) to talk.",
                      "Нажмите микрофон или удерживайте \(model.activationChord.displayName), чтобы говорить."), "waveform"),
            (model.ui("Connect OpenAI", "Подключите OpenAI"),
             model.ui("Paste your API key to start chatting.", "Вставьте ключ API, чтобы начать общение."), "key"),
            (model.ui("Your Mac, up close", "Ваш Mac крупным планом"),
             model.ui("Enable the access you need. Connect your iPhone from the Mac tab on your phone.",
                      "Выберите нужные разрешения. Подключите iPhone во вкладке Mac на телефоне."), "display")
        ]
    }

    var body: some View {
        let slide = labels[page]
        VStack(spacing: 20) {
            HStack {
                if page > 0 {
                    Button { move(to: page - 1) } label: {
                        Image(systemName: "chevron.left").frame(width: 36, height: 30)
                    }.buttonStyle(.plain).accessibilityLabel(model.ui("Back", "Назад"))
                }
                Spacer()
            }.frame(height: 32)
            Spacer(minLength: 0)
            ViewThatFits(in: .vertical) {
                slideContent(slide)
                ScrollView { slideContent(slide) }.scrollIndicators(.hidden)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                ForEach(labels.indices, id: \.self) { index in
                    Capsule().fill(index == page ? DoppikoTheme.accent : DoppikoTheme.line)
                        .frame(width: index == page ? 18 : 6, height: 5)
                }
            }.accessibilityHidden(true)
            Button { advance() } label: {
                Label(page == labels.count - 1 ? model.ui("Start", "Начать") : model.ui("Continue", "Далее"),
                      systemImage: "arrow.right")
                    .font(.headline).frame(width: 300, height: 48)
                    .background(DoppikoTheme.ink.opacity(0.075), in: Capsule())
                    .overlay { Capsule().strokeBorder(DoppikoTheme.line) }
            }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
            if page == 2 && !model.isKeyConfigured {
                Button(model.ui("Set up later", "Настроить позже")) { move(to: page + 1) }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(DoppikoTheme.muted)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkspaceBackdrop())
    }

    private func slideContent(_ slide: (title: String, detail: String, icon: String)) -> some View {
        VStack(spacing: 15) {
            DoppikoCursorMark(size: 70, reducedMotion: reduceMotion || model.reducedMotion)
            Image(systemName: slide.icon).font(.system(size: 25, weight: .light))
                .foregroundStyle(DoppikoTheme.accent).accessibilityHidden(true)
            Text(slide.title).font(DoppikoTheme.display(35)).accessibilityAddTraits(.isHeader)
            Text(slide.detail).font(DoppikoTheme.font(14)).foregroundStyle(DoppikoTheme.muted)
            if page == 2 { keyEntry }
            if page == 3 { accessChoices }
        }
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        .contentTransition(.opacity)
    }

    @ViewBuilder private var keyEntry: some View {
        if model.isKeyConfigured && !editingKey {
            Button { editingKey = true; keyFocused = true } label: {
                Label(model.ui("Replace saved key", "Заменить сохранённый ключ"), systemImage: "key")
            }.buttonStyle(.plain).foregroundStyle(DoppikoTheme.accent)
        } else {
            SecureField("sk-…", text: $model.apiKeyDraft)
                .textFieldStyle(.plain).focused($keyFocused).privacySensitive()
                .padding(12)
                .overlay {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(DoppikoTheme.accent.opacity(keyFocused ? 0.9 : 0.45))
                }
                .frame(maxWidth: 320)
                .accessibilityLabel(model.ui("OpenAI API key", "Ключ API OpenAI"))
                .onSubmit { advance() }
            if let error = model.lastError {
                Text(error).foregroundStyle(DoppikoTheme.muted).font(.caption)
            }
        }
    }

    private var accessChoices: some View {
        HStack(spacing: 8) {
            access(model.ui("Microphone", "Микрофон"), symbol: "mic", kind: "microphone", granted: model.microphoneGranted)
            access(model.ui("Screen", "Экран"), symbol: "display", kind: "screen", granted: model.screenGranted)
            access(model.ui("Control", "Управление"), symbol: "cursorarrow", kind: "accessibility", granted: model.accessibilityGranted)
        }
    }

    private func access(_ title: String, symbol: String, kind: String, granted: Bool) -> some View {
        Button { model.requestPermission(kind) } label: {
            Label(title, systemImage: granted ? "checkmark" : symbol)
        }.buttonStyle(DoppikoButtonStyle())
            .disabled(granted || model.requestingPermission != nil)
    }

    private func advance() {
        if page == 2 && (!model.isKeyConfigured || editingKey) {
            guard !model.apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                keyFocused = true
                return
            }
            model.saveAPIKey()
            guard model.lastError == nil else { return }
            editingKey = false
        }
        if page == labels.count - 1 { model.completeSetup() }
        else { move(to: page + 1) }
    }

    private func move(to newPage: Int) {
        keyFocused = false
        withAnimation(reduceMotion || model.reducedMotion ? nil : .easeInOut(duration: 0.22)) { page = newPage }
    }
}
