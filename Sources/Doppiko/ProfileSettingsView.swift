import SwiftUI

/// The same preferences remain editable after setup. API access, history,
/// credentials and permission grants are owned by the application model.
struct ProfileSettingsView: View {
    @Binding var profile: DoppikoUserProfile
    var isKeyConfigured: Bool
    var isPreviewingVoice = false
    var onPreviewVoice: () -> Void
    var onReplaySetup: () -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    private func t(_ en: String, _ ru: String) -> String { profile.language.text(en, ru) }

    var body: some View {
        VStack(alignment: .leading, spacing: 21) {
            HStack {
                Text(t("Personal", "Профиль")).font(DoppikoTheme.font(15, weight: .medium))
                Spacer()
                Button(t("Set up again", "Настроить заново"), action: onReplaySetup)
                    .buttonStyle(.plain).font(DoppikoTheme.font(11)).foregroundStyle(DoppikoTheme.muted)
                    .accessibilityIdentifier("profile.replay-setup")
            }
            HStack {
                Label(t("Language", "Язык"), systemImage: "globe")
                Spacer()
                Menu {
                    ForEach(AppLanguage.allCases) { language in
                        Button(language.nativeName) { profile.language = language }
                    }
                } label: { Text(profile.language.nativeName) }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityIdentifier("profile.language")
            }
            HStack(spacing: 20) {
                Label(t("Your name", "Ваше имя"), systemImage: "person.crop.circle")
                Spacer(minLength: 5)
                TextField(t("Optional", "Необязательно"), text: $profile.displayName)
                    .textFieldStyle(.plain).multilineTextAlignment(.trailing)
                    .frame(maxWidth: 200).accessibilityIdentifier("profile.name")
                    .onSubmit { profile.displayName = DoppikoUserProfile.cleanName(profile.displayName) }
            }
            VStack(alignment: .leading, spacing: 11) {
                Label(t("Motion", "Движение"), systemImage: "circle.dotted")
                HStack(spacing: 7) {
                    ForEach(MotionQuality.allCases) { motion in
                        Button { profile.motion = motion } label: {
                            Text(motion.title(in: profile.language)).font(DoppikoTheme.font(11, weight: .medium))
                                .frame(maxWidth: .infinity).padding(.vertical, 9)
                                .background(DoppikoTheme.ink.opacity(profile.motion == motion ? 0.12 : 0.035), in: Capsule())
                        }.buttonStyle(.plain).accessibilityIdentifier("profile.motion.\(motion.rawValue)")
                            .accessibilityAddTraits(profile.motion == motion ? .isSelected : [])
                    }
                }
                if systemReducedMotion {
                    Text(t("macOS Reduce Motion is on.", "В macOS включено уменьшение движения."))
                        .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
                } else if lowPowerMode {
                    Text(t("Low Power Mode reduces motion.", "Режим энергосбережения сокращает движение."))
                        .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
                }
            }
            HStack(spacing: 14) {
                Label(t("Voice", "Голос"), systemImage: "waveform")
                Spacer()
                Menu {
                    ForEach(DoppikoVoiceOption.all) { voice in
                        Button(voice.title) { profile.voice = voice.id }
                    }
                } label: {
                    Text(DoppikoVoiceOption.all.first(where: { $0.id == profile.voice })?.title ?? "Marin")
                }.menuStyle(.borderlessButton).fixedSize().disabled(isPreviewingVoice)
                    .accessibilityIdentifier("profile.voice")
                Button(action: onPreviewVoice) {
                    Image(systemName: isPreviewingVoice ? "waveform" : "play.fill")
                        .font(.system(size: 11)).frame(width: 25, height: 25)
                }.buttonStyle(.plain).disabled(!isKeyConfigured || isPreviewingVoice)
                    .accessibilityLabel(t("Preview voice", "Послушать голос"))
                    .accessibilityIdentifier("profile.voice-preview")
            }
            Text(t("OpenAI voice · Preview uses your balance.", "Озвучка OpenAI · Прослушивание расходует баланс."))
                .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
        }
        .font(DoppikoTheme.font(12))
        .onChange(of: profile.displayName) { _, value in
            let clean = DoppikoUserProfile.cleanEditingName(value)
            if clean != value { profile.displayName = clean }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}
