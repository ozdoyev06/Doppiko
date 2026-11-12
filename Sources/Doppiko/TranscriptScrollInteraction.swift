import AppKit
import SwiftUI

enum TranscriptScrollPolicy {
    static func remainingDistance(documentBounds: CGRect, visibleRect: CGRect, isFlipped: Bool) -> CGFloat? {
        guard documentBounds.minY.isFinite, documentBounds.maxY.isFinite,
              visibleRect.minY.isFinite, visibleRect.maxY.isFinite,
              documentBounds.height >= 0, visibleRect.height > 0 else { return nil }
        return max(0, isFlipped ? documentBounds.maxY - visibleRect.maxY : visibleRect.minY - documentBounds.minY)
    }

    static func followsLatest(remainingDistance: CGFloat) -> Bool {
        remainingDistance.isFinite && remainingDistance <= 44
    }
}

/// Reads native scroll intent, not content growth. Streaming text and window
/// resizing therefore cannot accidentally turn off following or yank a reader
/// back down. The monitor observes only this scroll view and returns every
/// event unchanged; it has no timer or global input observer.
struct TranscriptScrollInteraction: NSViewRepresentable {
    var followsLatest: Bool
    var onFollowLatestChanged: (Bool) -> Void

    func makeNSView(context: Context) -> TranscriptScrollInteractionView {
        let view = TranscriptScrollInteractionView()
        view.configuredFollowsLatest = followsLatest
        view.onFollowLatestChanged = onFollowLatestChanged
        return view
    }
    func updateNSView(_ nsView: TranscriptScrollInteractionView, context: Context) {
        nsView.configuredFollowsLatest = followsLatest
        nsView.onFollowLatestChanged = onFollowLatestChanged
        nsView.attachIfNeeded()
    }
    static func dismantleNSView(_ nsView: TranscriptScrollInteractionView, coordinator: ()) {
        nsView.detach()
    }
}

final class TranscriptScrollInteractionView: NSView {
    var configuredFollowsLatest = true
    private(set) var lastReportedFollowsLatest: Bool?
    var onFollowLatestChanged: ((Bool) -> Void)?
    private var eventMonitor: Any?
    private weak var observedScrollView: NSScrollView?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { detach() } else { attachIfNeeded() }
    }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); attachIfNeeded() }
    override func layout() { super.layout(); attachIfNeeded() }

    func attachIfNeeded() {
        guard window != nil, let scrollView = enclosingScrollView else { return }
        guard observedScrollView !== scrollView || eventMonitor == nil else { return }
        detach()
        observedScrollView = scrollView
        scrollView.identifier = NSUserInterfaceItemIdentifier("DoppikoTranscript")
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDragged, .keyDown]) { [weak self] event in
            guard let self, let scrollView = self.observedScrollView,
                  event.window === scrollView.window else { return event }
            if event.type == .keyDown {
                guard [UInt16(115), 116, 119, 121, 125, 126].contains(event.keyCode),
                      let responder = scrollView.window?.firstResponder as? NSView,
                      responder === scrollView || responder.isDescendant(of: scrollView) else { return event }
            } else {
                let point = scrollView.convert(event.locationInWindow, from: nil)
                guard scrollView.bounds.contains(point) else { return event }
            }
            // Native scrolling handles the event first. Measure its resulting
            // position once, rather than interpreting a stale pre-event rect.
            DispatchQueue.main.async { [weak self] in self?.reportUserScrollPosition() }
            return event
        }
    }

    func detach() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        observedScrollView = nil
    }

    /// Also used by the native fixture after moving only its own clip view.
    func reportUserScrollPosition() {
        guard let scrollView = observedScrollView, let document = scrollView.documentView,
              let distance = TranscriptScrollPolicy.remainingDistance(documentBounds: document.bounds,
                  visibleRect: scrollView.documentVisibleRect, isFlipped: document.isFlipped) else { return }
        let follows = TranscriptScrollPolicy.followsLatest(remainingDistance: distance)
        lastReportedFollowsLatest = follows
        onFollowLatestChanged?(follows)
    }
}
