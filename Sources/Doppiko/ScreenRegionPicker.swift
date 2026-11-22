import AppKit

@MainActor
final class ScreenRegionPicker {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private struct Region {
        let view: Surface
        let pixels: CGRect
    }

    private final class Surface: NSView {
        let snapshot: DesktopSnapshot
        let image: NSImage
        weak var picker: ScreenRegionPicker?
        var start: CGPoint?
        var drag: CGRect?
        var done: NSButton?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }

        init(snapshot: DesktopSnapshot, image: NSImage, size: CGSize) {
            self.snapshot = snapshot
            self.image = image
            super.init(frame: CGRect(origin: .zero, size:size))
        }
        required init?(coder: NSCoder) { nil }

        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            start = convert(event.locationInWindow, from:nil)
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let end = convert(event.locationInWindow, from:nil)
            drag = CGRect(x:min(start.x,end.x),y:min(start.y,end.y),width:abs(end.x-start.x),height:abs(end.y-start.y)).intersection(bounds)
            needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) {
            mouseDragged(with:event)
            if let drag, drag.width >= 4, drag.height >= 4 {
                let sx = CGFloat(snapshot.width)/bounds.width, sy = CGFloat(snapshot.height)/bounds.height
                picker?.add(CGRect(x:drag.minX*sx,y:drag.minY*sy,width:drag.width*sx,height:drag.height*sy).integral, on:self)
            }
            start = nil
            drag = nil
            needsDisplay = true
        }
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 36,76: picker?.finish()
            case 53: picker?.cancel()
            case 51,117: picker?.undo()
            default: super.keyDown(with:event)
            }
        }
        override func draw(_ dirtyRect: NSRect) {
            image.draw(in: bounds, from:.zero, operation:.copy, fraction:1, respectFlipped:true, hints:nil)
            NSColor.black.withAlphaComponent(0.24).setFill()
            bounds.fill()
            var entries: [(CGRect, String)] = (picker?.regions ?? []).enumerated().compactMap { index, region in
                guard region.view === self else { return nil }
                let sx = bounds.width/CGFloat(snapshot.width), sy = bounds.height/CGFloat(snapshot.height)
                let r = region.pixels
                return (CGRect(x:r.minX*sx,y:r.minY*sy,width:r.width*sx,height:r.height*sy),String(index+1))
            }
            if let drag { entries.append((drag,"")) }
            for (rect, number) in entries {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect:rect).addClip()
                image.draw(in:bounds,from:.zero,operation:.copy,fraction:1,respectFlipped:true,hints:nil)
                NSGraphicsContext.restoreGraphicsState()
                let outline = NSBezierPath(rect:rect.insetBy(dx:0.5,dy:0.5))
                NSColor.white.setStroke()
                outline.stroke()
                if !number.isEmpty {
                    let attr: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:12,weight:.semibold),.foregroundColor:NSColor.white]
                    let text = number as NSString, size = text.size(withAttributes:attr)
                    let badge = CGRect(x:rect.minX+3,y:rect.minY+3,width:size.width+10,height:size.height+3)
                    NSColor.black.withAlphaComponent(0.8).setFill()
                    NSBezierPath(roundedRect:badge,xRadius:4,yRadius:4).fill()
                    text.draw(at:CGPoint(x:badge.minX+5,y:badge.minY+1),withAttributes:attr)
                }
            }
        }
    }

    private var panels: [NSPanel] = []
    private var regions: [Region] = []
    private let completion: (Result<[PointingObservation], Error>?) -> Void
    private let language: AppLanguage

    init(language: AppLanguage, completion: @escaping (Result<[PointingObservation], Error>?) -> Void) {
        self.language = language
        self.completion = completion
    }

    func present(screens: [(NSScreen,DesktopSnapshot)]) throws {
        guard !screens.isEmpty else { throw DesktopError.captureFailed }
        for (screen,snapshot) in screens {
            guard let image = NSImage(data:snapshot.jpegData) else { cancel(); throw DesktopError.captureFailed }
            let panel = Panel(contentRect:screen.frame,styleMask:[.borderless],backing:.buffered,defer:false)
            panel.identifier = NSUserInterfaceItemIdentifier("DoppikoRegionPicker")
            panel.setFrame(screen.frame,display:false)
            panel.level = .screenSaver
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
            panel.hasShadow = false
            let surface = Surface(snapshot:snapshot,image:image,size:screen.frame.size)
            surface.picker = self
            panel.contentView = surface
            let done = NSButton(title:language.text("Done","Готово"),target:self,action:#selector(finish))
            done.bezelStyle = .rounded
            done.isEnabled = false
            surface.done = done
            let cancel = NSButton(title:language.text("Cancel","Отмена"),target:self,action:#selector(cancel))
            cancel.bezelStyle = .rounded
            let hint = NSTextField(labelWithString:language.text("Drag a frame around each object","Обведите рамкой каждый объект"))
            hint.textColor = .white
            let bar = NSStackView(views:[hint,cancel,done])
            bar.spacing = 10
            bar.edgeInsets = NSEdgeInsets(top:6,left:12,bottom:6,right:8)
            bar.wantsLayer = true
            bar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.83).cgColor
            bar.layer?.cornerRadius = 9
            bar.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(bar)
            NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo:surface.centerXAnchor),bar.bottomAnchor.constraint(equalTo:surface.bottomAnchor,constant:-20)])
            panels.append(panel)
            panel.orderFrontRegardless()
            panel.makeFirstResponder(surface)
        }
        let underMouse = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
        underMouse?.makeKeyAndOrderFront(nil)
    }

    private func add(_ rect: CGRect,on view: Surface) {
        guard !regions.contains(where: { $0.view === view && PointerGestureSession.sameObject($0.pixels,rect) }) else { return }
        regions.append(Region(view:view,pixels:rect))
        refresh()
    }
    private func undo() {
        if !regions.isEmpty { regions.removeLast(); refresh() }
    }
    private func refresh() {
        for panel in panels {
            let surface = panel.contentView as? Surface
            surface?.done?.isEnabled = !regions.isEmpty
            surface?.needsDisplay = true
        }
    }
    @objc func cancel() { dismiss(); completion(nil) }
    @objc private func finish() {
        guard !regions.isEmpty else { return }
        let result = Result {
            try regions.map { region in
                let r = region.pixels
                let item: [String:Any] = ["x":r.minX,"y":r.minY,"width":r.width,"height":r.height]
                return try ScreenObjectSelection.observations(from:[item],on:region.view.snapshot,minimum:1)[0]
            }
        }
        dismiss()
        completion(result)
    }
    private func dismiss() {
        panels.forEach { $0.orderOut(nil); $0.close() }
        panels.removeAll()
        regions.removeAll()
    }
}
