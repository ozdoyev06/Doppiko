import AppKit
import Combine
import SwiftUI

/// Frames invalidate this native surface alone, not the SwiftUI settings tree.
/// Vision and the unmirrored image share lower-left normalized coordinates.
struct CameraPreviewView: NSViewRepresentable {
    let model: CameraPreviewModel

    func makeNSView(context: Context) -> CameraPreviewSurface {
        let view = CameraPreviewSurface()
        view.connect(to: model)
        return view
    }

    func updateNSView(_ view: CameraPreviewSurface, context: Context) { view.connect(to: model) }

    static func dismantleNSView(_ view: CameraPreviewSurface, coordinator: ()) { view.disconnect() }
}

final class CameraPreviewSurface: NSView {
    private weak var source: CameraPreviewModel?
    private var subscription: AnyCancellable?
    private var frameImage: CameraPreviewFrame?
    override var isOpaque: Bool { true }
    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { false }

    func connect(to model: CameraPreviewModel) {
        guard source !== model else { return }
        source = model
        subscription = model.$frame.sink { [weak self] frame in
            self?.frameImage = frame
            self?.needsDisplay = true
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Прямая трансляция камеры с точками лица. Видео обрабатывается на этом Mac.")
    }

    func disconnect() {
        subscription = nil
        source = nil
        frameImage = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()
        guard let frame = frameImage, let context = NSGraphicsContext.current?.cgContext,
              bounds.width > 0, bounds.height > 0, frame.image.width > 0, frame.image.height > 0 else { return }
        let scale = min(bounds.width / CGFloat(frame.image.width), bounds.height / CGFloat(frame.image.height))
        let size = CGSize(width: CGFloat(frame.image.width) * scale, height: CGFloat(frame.image.height) * scale)
        let imageRect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                               width: size.width, height: size.height)
        context.interpolationQuality = .medium
        context.draw(frame.image, in: imageRect)

        // Do not mirror, crop, or flip either layer. A point is mapped through
        // the same aspect-fit rectangle as its exact processed camera frame.
        context.saveGState()
        context.clip(to: imageRect)
        let radius = max(1.2, min(1.8, imageRect.width / 440))
        context.setFillColor(NSColor.white.withAlphaComponent(0.9).cgColor)
        context.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 2,
                          color: NSColor.black.withAlphaComponent(0.65).cgColor)
        for point in frame.landmarks where point.x.isFinite && point.y.isFinite
            && (0...1).contains(point.x) && (0...1).contains(point.y) {
            let location = CGPoint(x: imageRect.minX + point.x * imageRect.width,
                                   y: imageRect.minY + point.y * imageRect.height)
            context.fillEllipse(in: CGRect(x: location.x - radius, y: location.y - radius,
                                           width: radius * 2, height: radius * 2))
        }
        context.restoreGState()
    }
}
