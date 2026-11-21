import SwiftUI

struct AICursorSettingsView: View {
    @Binding var preferences: AICursorPreferences
    var language: AppLanguage = .english

    private func t(_ en: String, _ ru: String) -> String { language.text(en, ru) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(t("AI pointer", "Курсор ИИ"))
                .font(DoppikoTheme.font(12, weight: .medium)).foregroundStyle(DoppikoTheme.muted)

            HStack(spacing: 12) {
                Image(systemName: "cursorarrow").foregroundStyle(DoppikoTheme.muted).frame(width: 19)
                Text(t("Appearance", "Вид курсора"))
                Spacer()
                Menu {
                    ForEach(AICursorControlMode.allCases) { mode in
                        Button {
                            preferences.controlMode = mode
                        } label: {
                            if preferences.controlMode.normalized == mode {
                                Label(mode.title(in: language), systemImage: "checkmark")
                            } else {
                                Text(mode.title(in: language))
                            }
                        }
                    }
                } label: {
                    Text(preferences.controlMode.title(in: language))
                }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityIdentifier("settings.ai-pointer.appearance")
            }

            if preferences.showsAssistantPointer {
                HStack {
                    Spacer()
                    AICursorPreview(preferences: preferences, language: language)
                        .frame(width: 160, height: 42).accessibilityHidden(true)
                    Spacer()
                }
                HStack(spacing: 7) {
                    ForEach(AICursorStyle.allCases) { style in
                        Button {
                            preferences.style = style
                        } label: {
                            Label(style.title(in: language), systemImage: symbol(for: style))
                                .font(DoppikoTheme.font(11, weight: .medium))
                                .frame(maxWidth: .infinity).padding(.vertical, 9)
                                .background(DoppikoTheme.ink.opacity(preferences.style == style ? 0.12 : 0.035), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.ai-pointer.style.\(style.rawValue)")
                        .accessibilityAddTraits(preferences.style == style ? .isSelected : [])
                    }
                }

                HStack(spacing: 12) {
                    Text(t("Size", "Размер"))
                    Spacer()
                    HStack(spacing: 5) {
                        ForEach(AICursorSize.allCases) { size in
                            Button {
                                preferences.size = size
                            } label: {
                                Text(size.title).font(DoppikoTheme.font(11, weight: .medium))
                                    .frame(width: 34, height: 26)
                                    .background(DoppikoTheme.ink.opacity(preferences.size == size ? 0.12 : 0.035), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(sizeTitle(size))
                            .accessibilityIdentifier("settings.ai-pointer.size.\(size.rawValue)")
                            .accessibilityAddTraits(preferences.size == size ? .isSelected : [])
                        }
                    }
                }

                HStack(spacing: 12) {
                    Text(t("Step captions", "Подписи действий"))
                    Spacer()
                    Toggle(t("Step captions", "Подписи действий"), isOn: $preferences.showsCaptions)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .accessibilityIdentifier("settings.ai-pointer.captions")
                }
            }

            Text(t("Both pointers can click, drag, scroll and type with Accessibility access. Mac has one mouse: Doppiko moves it while acting. Press Escape or Stop to stop.",
                   "Оба вида курсора умеют нажимать, перетаскивать, прокручивать и вводить текст с доступом «Универсальный доступ». На Mac одна мышь: Doppiko двигает её во время действий. Нажмите Escape или «Стоп», чтобы остановить."))
                .font(DoppikoTheme.font(10)).foregroundStyle(DoppikoTheme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(DoppikoTheme.font(12))
    }

    private func symbol(for style: AICursorStyle) -> String {
        switch style {
        case .cursor: return "text.bubble"
        case .bird: return "bird"
        case .soft: return "circle"
        case .dot: return "circle.fill"
        }
    }

    private func sizeTitle(_ size: AICursorSize) -> String {
        switch size {
        case .small: return t("Small pointer", "Маленький курсор")
        case .medium: return t("Medium pointer", "Средний курсор")
        case .large: return t("Large pointer", "Большой курсор")
        }
    }
}
