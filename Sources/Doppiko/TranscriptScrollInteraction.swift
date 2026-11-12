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

@MainActor
final class TranscriptScrollState: ObservableObject {
    @Published private(set) var followsLatest = true
    private(set) var intentRevision: UInt64 = 0
    private weak var viewport: TranscriptScrollInteractionView?

    func resumeFollowing() {
        intentRevision &+= 1
        if !followsLatest { followsLatest = true }
        viewport?.positionAtLatest(revision: intentRevision)
    }

    func userScrolled(remainingDistance: CGFloat) {
        intentRevision &+= 1
        let next = TranscriptScrollPolicy.followsLatest(remainingDistance: remainingDistance)
        if followsLatest != next { followsLatest = next }
    }

    fileprivate func attach(_ view: TranscriptScrollInteractionView) {
        guard viewport !== view else { return }
        viewport = view
        if followsLatest { view.positionAtLatest(revision: intentRevision) }
    }
    fileprivate func detach(_ view: TranscriptScrollInteractionView) {
        if viewport === view { viewport = nil }
    }
}

/// Reads native scroll intent, not content growth. Streaming text and window
/// resizing therefore cannot accidentally turn off following or yank a reader
/// back down. The monitor observes only this scroll view and returns every
/// event unchanged; it has no timer or global input observer.
struct TranscriptScrollInteraction: NSViewRepresentable {
    let state: TranscriptScrollState

    func makeNSView(context: Context) -> TranscriptScrollInteractionView {
        let view = TranscriptScrollInteractionView()
        view.scrollState = state
        return view
    }
    func updateNSView(_ nsView: TranscriptScrollInteractionView, context: Context) {
        if nsView.scrollState !== state {
            nsView.detach()
            nsView.scrollState = state
        }
        nsView.attachIfNeeded()
    }
    static func dismantleNSView(_ nsView: TranscriptScrollInteractionView, coordinator: ()) {
        nsView.detach()
    }
}

final class TranscriptScrollInteractionView: NSView {
    var scrollState: TranscriptScrollState?
    private(set) var lastReportedFollowsLatest: Bool?
    private var eventMonitor: Any?
    private weak var observedScrollView: NSScrollView?
    private var positionTask: Task<Void, Never>?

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
        scrollState?.attach(self)
    }

    func detach() {
        positionTask?.cancel(); positionTask = nil
        scrollState?.detach(self)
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
        scrollState?.userScrolled(remainingDistance: distance)
    }

    /// Initial/reopen positioning is a bounded request, never a persistent
    /// content-size anchor. Any subsequent user scroll invalidates every pass
    /// synchronously, even if an offscreen representable update is deferred.
    fileprivate func positionAtLatest(revision: UInt64) {
        positionTask?.cancel()
        guard let state = scrollState else { return }
        positionTask = Task { @MainActor [weak self, weak state] in
            for pass in 0..<4 {
                if pass > 0 { try? await Task.sleep(for: .milliseconds(16)) }
                guard !Task.isCancelled, let self, let state,
                      self.scrollState === state, state.followsLatest, state.intentRevision == revision,
                      let scroll = self.observedScrollView, let document = scroll.documentView else { return }
                scroll.layoutSubtreeIfNeeded()
                document.layoutSubtreeIfNeeded()
                let visible = scroll.documentVisibleRect
                guard document.bounds.height > 0, visible.height > 0 else { continue }
                let y = document.isFlipped ? max(document.bounds.minY, document.bounds.maxY - visible.height) : document.bounds.minY
                scroll.contentView.scroll(to: CGPoint(x: scroll.contentView.bounds.minX, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }
}
