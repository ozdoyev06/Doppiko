import SwiftUI

struct WorkspaceBackdrop: View {
    var body: some View {
        DoppikoTheme.canvas.accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// The sidebar and compact panel carry the material. Editing surfaces use
/// an opaque fill so typing and selection have consistent contrast.
struct WorkspaceGlass: View {
    var radius: CGFloat = 12
    var polished = false
    var body: some View {
        RoundedRectangle(cornerRadius: min(radius, 14), style: .continuous)
            .fill(polished ? DoppikoTheme.paper : DoppikoTheme.sidebar)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Show the actual configured gesture wherever voice input is offered.
struct VoiceShortcutKeys: View {
    let chord: ActivationChord
    var body: some View {
        HStack(spacing: 3) {
            ForEach(chord.displayName.components(separatedBy: " + "), id: \.self) { key in
                Text(key).font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(DoppikoTheme.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            }
        }.foregroundStyle(DoppikoTheme.muted).accessibilityLabel(chord.displayName)
    }
}
