import SwiftUI

struct AICursorSettingsView: View {
    @Binding var preferences: AICursorPreferences
    var language: AppLanguage = .english
    private func t(_ en: String, _ ru: String) -> String { language.text(en, ru) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(t("AI pointer", "Курсор ИИ")).font(DoppikoTheme.font(15, weight: .medium))
                Spacer()
                AICursorPreview(preferences: preferences, language: language).frame(width: 156, height: 48)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 7) {
                ForEach(AICursorStyle.allCases) { style in
                    Button { preferences.style = style } label: {
                        Text(style.title(in: language)).frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(Color.white.opacity(preferences.style == style ? 0.12 : 0.035), in: Capsule())
                    }.buttonStyle(.plain).accessibilityAddTraits(preferences.style == style ? .isSelected : [])
                        .accessibilityIdentifier("cursor.style.\(style.rawValue)")
                }
                ForEach(AICursorSize.allCases) { size in
                    Button { preferences.size = size } label: {
                        Text(size.title).frame(width: 27, height: 30)
                            .background(Color.white.opacity(preferences.size == size ? 0.12 : 0.035), in: Capsule())
                    }.buttonStyle(.plain).accessibilityAddTraits(preferences.size == size ? .isSelected : [])
                        .accessibilityLabel(t("Pointer size ", "Размер курсора ") + size.title)
                        .accessibilityIdentifier("cursor.size.\(size.rawValue)")
                }
            }
            Toggle(t("Short captions", "Короткие подписи"), isOn: $preferences.showsCaptions)
                .toggleStyle(.switch).controlSize(.mini).accessibilityIdentifier("cursor.captions")
            HStack {
                Text(t("Control", "Управление"))
                Spacer()
                Menu {
                    ForEach(AICursorControlMode.allCases) { mode in
                        Button(mode.title(in: language)) { preferences.controlMode = mode }
                    }
                } label: { Text(preferences.controlMode.title(in: language)) }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityIdentifier("cursor.control-mode")
            }
            Text(preferences.controlMode == .independent
                 ? t("Your pointer stays yours. Some apps require system control.", "Ваша мышь остаётся свободной. Некоторым приложениям нужно системное управление.")
                 : t("Doppiko moves the system pointer while acting.", "Во время действий Doppiko перемещает системную мышь."))
                .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.muted)
        }
        .font(DoppikoTheme.font(12))
    }
}
