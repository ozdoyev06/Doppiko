import SwiftUI
struct AICursorSettingsView: View {
    @Binding var preferences: AICursorPreferences
    var language: AppLanguage = .english
    var body: some View {
        Text(language.text("Doppiko uses your system pointer for actions and pointing.", "Doppiko использует вашу системную мышь для действий и указания."))
            .font(.system(size: 13)).foregroundStyle(.secondary)
    }
}
