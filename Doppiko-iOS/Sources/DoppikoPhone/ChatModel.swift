import SwiftUI

enum ChatModel: String, CaseIterable {
    case terra = "gpt-6.1-terra"
    case luna = "gpt-6-luna"
    case mini = "gpt-5-mini"
    case compact = "gpt-4.1-mini"

    var title: String {
        switch self {
        case .terra: return "GPT-6.1 Terra"
        case .luna: return "GPT-6 Luna"
        case .mini: return "GPT-5 mini"
        case .compact: return "GPT-4.1 mini"
        }
    }
}

struct ModelMenu: View {
    @AppStorage("chat.model") var model = ChatModel.terra
    var body: some View {
        Picker(selection: $model) {
            ForEach(ChatModel.allCases, id: \.self) { item in
                Text(item.title).tag(item)
            }
        } label: {
            Label("GPT", systemImage: "cpu")
        }
        #if os(watchOS)
        .pickerStyle(.navigationLink)
        #else
        .pickerStyle(.menu)
        #endif
        .tint(.purple)
    }
}
