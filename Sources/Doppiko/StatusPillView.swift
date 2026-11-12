import SwiftUI

/// Quiet, truthful status; no simulated audio waveform or cursor companion.
struct StatusPillView: View {
    @ObservedObject var model: AppModel
    var stop: () -> Void
    var openConversation: () -> Void

    private var label: String {
        if model.mode == .thinking && !model.transcriptPreview.isEmpty { return String(model.transcriptPreview.prefix(28)) }
        switch model.mode {
        case .idle: return "Doppiko"
        case .listening: return model.microphoneReady ? "Слушаю" : "Включаю микрофон"
        case .thinking: return "Обрабатываю"
        case .speaking: return "Отвечаю"
        case .working: return "Выполняю"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: openConversation) {
                HStack(spacing: 8) {
                    if model.mode == .thinking || (model.mode == .listening && !model.microphoneReady) {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: model.mode == .listening ? "mic" : model.mode == .speaking ? "waveform" : "cursorarrow")
                            .font(.system(size: 11))
                    }
                    Text(label).font(.system(size: 12))
                    Spacer(minLength: 0)
                }.frame(maxWidth: .infinity).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Открыть Doppiko. \(label)")
            Button(action: stop) {
                Image(systemName: "stop.fill").font(.system(size: 9)).frame(width: 22, height: 24)
            }.buttonStyle(.plain).accessibilityLabel("Остановить Doppiko")
        }
        .padding(.horizontal, 12).frame(width: 196, height: 36)
        .foregroundStyle(Color(white: 0.9))
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 10))
        .preferredColorScheme(.dark)
    }
}
