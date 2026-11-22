import AppKit
import SwiftUI

enum GuideCardLayout {
    /// AppKit coordinates. Prefer the side nearest the pointer tip that leaves the subject clear.
    static func frame(at tip: CGPoint, avoiding subject: CGRect, size: CGSize, visible: CGRect) -> CGRect {
        let safe = visible.insetBy(dx: 10, dy: 10)
        let w = min(size.width, safe.width), h = min(size.height, safe.height)
        let gap: CGFloat = 18
        let candidates = [
            CGPoint(x: subject.maxX + gap, y: tip.y - h * 0.68),
            CGPoint(x: subject.minX - gap - w, y: tip.y - h * 0.68),
            CGPoint(x: tip.x - w * 0.5, y: subject.minY - gap - h),
            CGPoint(x: tip.x - w * 0.5, y: subject.maxY + gap)
        ]
        let frames = candidates.map {
            CGRect(x: min(max($0.x, safe.minX), safe.maxX - w), y: min(max($0.y, safe.minY), safe.maxY - h), width: w, height: h)
        }
        func score(_ frame: CGRect) -> CGFloat {
            let overlap = frame.intersection(subject)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            let dx = max(0, max(frame.minX - tip.x, tip.x - frame.maxX))
            let dy = max(0, max(frame.minY - tip.y, tip.y - frame.maxY))
            return (frame.insetBy(dx: -6, dy: -6).contains(tip) ? w * h * 4 : 0) + area + hypot(dx, dy) * 0.05
        }
        return frames.min { score($0) < score($1) } ?? .zero
    }
}

@MainActor
final class GuideCardPager: ObservableObject {
    @Published private(set) var images: [NSImage]
    private(set) var reference: GuideReferencePhoto?
    @Published private(set) var index = 0
    init(images: [NSImage]) { self.images = images }
    func append(_ photo: GuideReferencePhoto) {
        guard reference == nil, let image = NSImage(data: photo.data) else { return }
        reference = photo
        images.append(image)
    }
    func move(_ delta: Int) { index = min(max(0, index + delta), max(0, images.count - 1)) }
}

private struct GuideCardView: View {
    @ObservedObject var pager: GuideCardPager
    let stop: GuideStop
    let language: AppLanguage
    let size: CGSize
    let reducedMotion: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !pager.images.isEmpty {
                ZStack(alignment: .bottomTrailing) {
                    Color.black
                    Image(nsImage: pager.images[pager.index])
                        .resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .id(pager.index).transition(.opacity)
                        .accessibilityLabel(stop.title)
                    if pager.images.count > 1 {
                        HStack(spacing: 5) {
                            pageButton("chevron.left", language.text("Previous image", "Предыдущее изображение"), -1)
                            Text("\(pager.index + 1) / \(pager.images.count)")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                            pageButton("chevron.right", language.text("Next image", "Следующее изображение"), 1)
                        }
                        .padding(.horizontal, 4).background(.black.opacity(0.78), in: Capsule()).padding(8)
                    }
                }
                .frame(height: min(150, size.height * 0.55))
                .clipped().animation(reducedMotion ? nil : .easeOut(duration: 0.14), value: pager.index)
                .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        pager.move(value.translation.width < 0 ? 1 : -1)
                    }
                })
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    if !stop.title.isEmpty {
                        Text(verbatim: stop.title).font(.system(size: 16, weight: .semibold))
                    }
                    Text(verbatim: stop.detail).font(.system(size: 13.5)).lineSpacing(2)
                        .foregroundStyle(.white.opacity(0.9))
                    if pager.index == pager.images.count - 1, let photo = pager.reference {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(photo.attribution, forType: .string)
                        } label: {
                            Label(photo.artist + " · " + photo.license, systemImage: "doc.on.doc")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                            .help(language.text("Copy photo source and license", "Скопировать источник фото и лицензию"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(13)
            }
        }
        .frame(width: size.width, height: size.height)
        .foregroundStyle(.white)
        .background(Color(nsColor: NSColor(srgbRed: 0.105, green: 0.108, blue: 0.123, alpha: 0.98)))
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
    }
    private func pageButton(_ symbol: String, _ label: String, _ direction: Int) -> some View {
        Button { pager.move(direction) } label: {
            Image(systemName: symbol).font(.system(size: 11.5, weight: .semibold))
                .frame(width: 25, height: 25).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
        .disabled(direction < 0 ? pager.index == 0 : pager.index + 1 == pager.images.count)
    }
}

private final class GuideInfoPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class GuideCard {
    private var panel: GuideInfoPanel?
    private(set) var pager: GuideCardPager?
    var isVisible: Bool { panel?.isVisible == true }
    private var generation = UUID()

    func show(_ stop: GuideStop, source: CGImage, language: AppLanguage, reducedMotion: Bool) throws {
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let tip = CGPoint(x: stop.point.x, y: height - stop.point.y)
        guard let display = NSScreen.screens.first(where: { CompanionGeometry.containsInclusive(tip, in: $0.frame) }) else {
            throw DesktopError.invalidCoordinates
        }
        let target = CGRect(x: stop.subject.minX, y: height - stop.subject.maxY, width: stop.subject.width, height: stop.subject.height)
        let rect = GuideCardLayout.frame(at: tip, avoiding: target, size: CGSize(width: 276, height: 258), visible: display.visibleFrame)
        let images = stop.imageRects.compactMap { source.cropping(to: $0) }.map { NSImage(cgImage: $0, size: .zero) }
        guard !images.isEmpty else { throw DesktopError.captureFailed }
        let pager = GuideCardPager(images: images)
        self.pager = pager
        let window = panel ?? GuideInfoPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        generation = UUID()
        window.identifier = .init("DoppikoGuideCard")
        window.title = stop.title
        window.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        window.level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.animationBehavior = .none
        window.contentView = FirstMouseHostingView(rootView: GuideCardView(pager: pager, stop: stop, language: language, size: rect.size, reducedMotion: reducedMotion))
        window.setFrame(rect, display: true)
        window.alphaValue = reducedMotion ? 1 : 0
        window.orderFrontRegardless()
        panel = window
        if !reducedMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                window.animator().alphaValue = 1
            }
        }
    }

    func hide(animated: Bool = false) {
        guard let window = panel else { return }
        let id = UUID()
        generation = id
        guard animated, window.isVisible else { window.orderOut(nil); pager = nil; panel = nil; return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == id else { return }
                window.orderOut(nil); self.pager = nil; self.panel = nil
            }
        }
    }
}
