import SwiftUI

struct DeskGlyph: View {
    let role: DoppikoIcon
    var body: some View {
        Image(systemName: role.systemName)
            .resizable().scaledToFit().symbolRenderingMode(.monochrome)
    }
}

extension DoppikoIcon {
    static func control(named name: String) -> Self? {
        switch name {
        case "clock", "clock.fill": return .history
        case "gearshape", "gearshape.fill": return .settings
        case "bubble.left", "text.bubble.fill": return .chat
        case "speaker.wave.2.fill": return .sound
        case "arrow.left": return .back
        case "arrow.right": return .next
        case "arrow.up.left.and.arrow.down.right": return .expand
        case "mic.fill", "mic.slash": return .microphone
        default: return allCases.first { $0.systemName == name }
        }
    }
}
