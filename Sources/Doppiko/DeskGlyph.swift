import SwiftUI

/// Open paths on a 24-point grid. Names describe actions rather than SF artwork.
struct DeskGlyph: View {
    let role: DoppikoIcon
    var body: some View {
        Canvas { ctx, size in
            ctx.scaleBy(x: size.width / 24, y: size.height / 24)
            var path = Path()
            func trace(_ xy: [CGFloat]) {
                path.move(to: CGPoint(x: xy[0], y: xy[1]))
                for i in stride(from: 2, to: xy.count, by: 2) { path.addLine(to: CGPoint(x: xy[i], y: xy[i+1])) }
            }
            func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat = 2) {
                path.addRoundedRect(in: CGRect(x:x,y:y,width:w,height:h), cornerSize: CGSize(width:radius,height:radius))
            }
            switch role {
            case .copy: box(8,8,12,13); trace([5,16,3,16,3,3,15,3,15,5])
            case .check: trace([3,12,9,18,21,5])
            case .voice, .sound: trace([3,11,6,11,11,6,11,18,6,14,3,14,3,11]); trace([15,8,18,12,15,16]); trace([18,5,22,12,18,19])
            case .mute: trace([3,10,6,10,11,6,11,18,6,14,3,14,3,10]); trace([15,9,21,15]); trace([21,9,15,15])
            case .compose, .edit: trace([4,19,5,14,16,3,20,7,9,18,4,19]); trace([13,6,17,10])
            case .history: box(3,3,18,18,9); trace([12,7,12,13,16,15])
            case .settings: trace([3,7,8,7]); box(8,4,4,6); trace([12,7,21,7]); trace([3,17,14,17]); box(14,14,4,6); trace([18,17,21,17])
            case .microphone: box(9,2,6,13,3); trace([5,11,5,14,8,18,16,18,19,14,19,11]); trace([12,18,12,22])
            case .send: trace([5,12,12,5,19,12]); trace([12,5,12,21])
            case .stop: box(5,5,14,14)
            case .pause: trace([8,4,8,20]); trace([16,4,16,20])
            case .play: trace([7,4,20,12,7,20,7,4])
            case .back, .collapse: trace(role == .back ? [15,4,7,12,15,20] : [4,15,12,7,20,15])
            case .next: trace([9,4,17,12,9,20])
            case .screen, .computer: box(2,4,20,14); trace([8,21,16,21]); trace([12,18,12,21])
            case .expand, .externalLink: trace([8,16,20,4,12,4]); trace([20,4,20,12])
            case .search: box(3,3,13,13,6.5); trace([14,14,21,21])
            case .trash: trace([3,6,21,6]); trace([6,7,7,21,17,21,18,7]); trace([9,3,15,3])
            case .chat: box(2,4,20,14); trace([6,18,6,22,11,18])
            case .folder: trace([3,6,9,6,12,9,21,9,21,19,3,19,3,6])
            case .privacy: trace([12,2,20,5,19,14,16,18,12,21,8,18,5,14,4,5,12,2])
            case .key: box(3,3,10,10,5); trace([12,12,20,20,22,18]); trace([16,16,19,13])
            case .person: box(8,3,8,8,4); trace([3,21,4,17,8,14,16,14,20,17,21,21])
            case .language: box(2,2,20,20,10); box(8,2,8,20,4); trace([3,12,21,12])
            case .addons: box(3,3,8,8); box(14,3,7,8); box(3,14,8,7); trace([14,17,21,17]); trace([18,14,18,21])
            case .motion: trace([2,15,7,15,10,5,14,19,17,10,22,10])
            case .shortcut: box(2,5,20,14); trace([6,9,8,9]); trace([11,9,13,9]); trace([16,9,18,9]); trace([7,15,17,15])
            case .warning: trace([12,3,22,20,2,20,12,3]); trace([12,10,12,14]); trace([12,17,12,17.6])
            case .download: trace([12,3,12,15,7,10]); trace([12,15,17,10]); trace([3,16,3,21,21,21,21,16])
            }
            ctx.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }.accessibilityHidden(true)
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
