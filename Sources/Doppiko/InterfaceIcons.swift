import SwiftUI

/// One quiet symbol family for Doppiko's controls. Brand identity is drawn
/// separately by DoppikoCursorMark; SF Symbols are used only inside the UI.
enum DoppikoIcon: String, CaseIterable {
    case chat, history, settings, addons, compose, microphone, send, stop
    case collapse, expand, privacy, key, voice, check, back, next, language
    case person, motion, shortcut, screen, computer, copy, trash, folder
    case download, pause, play, edit, search, warning, externalLink, sound, mute

    var systemName: String {
        switch self {
        case .chat: return "text.bubble"
        case .history: return "clock.arrow.circlepath"
        case .settings: return "slider.horizontal.3"
        case .addons: return "square.stack.3d.up"
        case .compose: return "square.and.pencil"
        case .microphone: return "mic"
        case .send: return "arrow.up"
        case .stop: return "stop.fill"
        case .collapse: return "chevron.compact.up"
        case .expand: return "arrow.up.left.and.arrow.down.right"
        case .privacy: return "hand.raised"
        case .key: return "key.horizontal"
        case .voice: return "waveform"
        case .check: return "checkmark"
        case .back: return "chevron.left"
        case .next: return "arrow.right"
        case .language: return "globe"
        case .person: return "person.crop.circle"
        case .motion: return "circle.dotted.circle"
        case .shortcut: return "command"
        case .screen: return "rectangle.on.rectangle"
        case .computer: return "cursorarrow.motionlines"
        case .copy: return "doc.on.doc"
        case .trash: return "trash"
        case .folder: return "folder"
        case .download: return "arrow.down"
        case .pause: return "pause.fill"
        case .play: return "play.fill"
        case .edit: return "pencil"
        case .search: return "magnifyingglass"
        case .warning: return "exclamationmark.circle"
        case .externalLink: return "arrow.up.right"
        case .sound: return "speaker.wave.2"
        case .mute: return "speaker.slash"
        }
    }
}

struct DoppikoSymbol: View {
    let icon: DoppikoIcon
    var size: CGFloat = 15
    var weight: Font.Weight = .regular

    init(_ icon: DoppikoIcon, size: CGFloat = 15, weight: Font.Weight = .regular) {
        self.icon = icon
        self.size = size
        self.weight = weight
    }

    var body: some View {
        DeskGlyph(role: icon).frame(width: size, height: size)
            .font(.system(size: size, weight: weight, design: .rounded))
            .symbolRenderingMode(.monochrome)
            .accessibilityHidden(true)
    }
}
