import AppKit
import XCTest
@testable import Doppiko

final class SelectedImageShareTests: XCTestCase {
    @MainActor func testPendingDeliverySurvivesReopenOnlyInItsOriginalChat() throws {
        let fixture = try LocalImageChat()
        defer { fixture.cleanUp() }
        let thread = UUID()
        let batch = try SelectedImageBatch(items:[["object":1],["object":2]],source:nil) { fixture.originals[$0-1] }
        let draft = ImageShareDraft(thread:thread,batch:batch,messenger:"Telegram",recipient:"Ануар",caption:"Два здания")
        try PointingMemory(root:fixture.root).savePendingShare(draft,thread:thread)
        let reopened = PointingMemory(root:fixture.root)
        let restored = try XCTUnwrap(reopened.pendingShare(thread))
        XCTAssertEqual(restored.recipient,draft.recipient)
        XCTAssertEqual(restored.messenger,draft.messenger)
        XCTAssertEqual(restored.caption,draft.caption)
        XCTAssertEqual(restored.batch.images.map(\.bytes),fixture.originals)
        XCTAssertNil(reopened.pendingShare(UUID()))
        try reopened.savePendingShare(nil,thread:thread)
        XCTAssertNil(PointingMemory(root:fixture.root).pendingShare(thread))
    }

    @MainActor func testSuppliedStorageNotice() async throws {
        guard let path = ProcessInfo.processInfo.environment["DOPPIKO_STORAGE_FIXTURE"] else { throw XCTSkip("Requires local screenshot") }
        let data = try Data(contentsOf:URL(fileURLWithPath:path))
        let image = try XCTUnwrap(NSBitmapImageRep(data:data))
        let frame = DesktopSnapshot(jpegData:data,width:image.pixelsWide,height:image.pixelsHigh,displayBounds:CGRect(x:0,y:0,width:image.pixelsWide,height:image.pixelsHigh),displayID:1,cursor:.zero,trail:[],capturedAt:Date())
        let evidence = ShareScreenEvidence(frame:frame,pid:42)
        let valid = try await evidence.storageNotice(button:CGRect(x:986,y:824,width:76,height:48),body:CGRect(x:765,y:602,width:515,height:195))
        XCTAssertTrue(valid)
        let settings = try await evidence.storageNotice(button:CGRect(x:830,y:891,width:385,height:51),body:CGRect(x:765,y:602,width:515,height:195))
        XCTAssertFalse(settings)
    }

    @MainActor func testSuppliedRussianTelegramPreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["DOPPIKO_TELEGRAM_PREVIEW_FIXTURE"] else { throw XCTSkip("Requires the local Telegram screenshot") }
        let data = try Data(contentsOf:URL(fileURLWithPath:path))
        let image = try XCTUnwrap(NSBitmapImageRep(data:data))
        let w = image.pixelsWide, h = image.pixelsHigh
        let frame = DesktopSnapshot(jpegData:data,width:w,height:h,displayBounds:CGRect(x:0,y:0,width:w,height:h),displayID:1,cursor:.zero,trail:[],capturedAt:Date())
        let evidence = ShareScreenEvidence(frame:frame,pid:42)
        func box(_ x:CGFloat,_ y:CGFloat,_ width:CGFloat,_ height:CGFloat) -> CGRect {
            CGRect(x:x*CGFloat(w)/2024,y:y*CGFloat(h)/1312,width:width*CGFloat(w)/2024,height:height*CGFloat(h)/1312)
        }
        let recipient = try await evidence.matchesName("Ануар",in:box(695,29,110,42),header:true)
        XCTAssertTrue(recipient)
        let titles = try await ShareScreenEvidence.lines(in:frame.croppedImage(box(945,249,140,52)))
        XCTAssertTrue(titles.map(ShareScreenEvidence.normalized).contains("4 медиа"),"Title OCR: " + titles.joined())
    }

    @MainActor func testDescribingASelectionDoesNotTurnSendingIntoDrawing() {
        for text in ["Отправь снимки выделенных зданий человеку","Отправь эти картинки Анне","Share these two images in Telegram"] {
            XCTAssertTrue(SelectedImageShareIntent.matches(text),text)
            XCTAssertFalse(AppModel.requestCreatesDrawing(text),text)
        }
        for text in ["Отправь выделенные мной здания человеку","Send Alice the buildings I circled","Нарисуй здание и отправь его", "Покажи здания на экране", "Отправь текст о выделенных зданиях",
                     "Не отправляй выделенные картинки", "Как отправить скриншот?", "Я уже отправил снимок",
                     "Draw a building and send it to Mary","Send the names of the buildings I selected","Don't send the screenshots"] {
            XCTAssertFalse(SelectedImageShareIntent.matches(text),text)
        }
        XCTAssertTrue(SelectedImageShareIntent.matches("Отправь их Анне",hasPointerSelection:true))
        XCTAssertEqual(SelectedImageShareIntent.minimumCount("Вот это здание и вот это здание отправь Тиму"),2)
        XCTAssertEqual(SelectedImageShareIntent.minimumCount("Отправь четыре здания Тиму"),4)
    }

    @MainActor func testBareFollowupsAndNewPayloadsCannotBorrowAnUnrelatedSelection() {
        for t in ["отправить","Ну давай, отправь","скинь их","Please send them"] {
            XCTAssertTrue(SelectedImageShareIntent.matches(t,hasPointerSelection:true),t)
            XCTAssertTrue(SelectedImageShareIntent.bareDelivery(t),t)
            XCTAssertFalse(SelectedImageShareIntent.matches(t),t)
        }
        for t in ["Отправь файл в Telegram","Не отправляй их","Send a message to Alice in Telegram"] {
            XCTAssertFalse(SelectedImageShareIntent.matches(t,hasPointerSelection:true),t)
        }
        for t in ["Отправь весь экран в Telegram","Отправь новый скриншот","Send the new screenshot"] {
            XCTAssertFalse(SelectedImageShareIntent.usesSavedSelection(t),t)
        }
        XCTAssertTrue(SelectedImageShareIntent.requestsSubset("Отправь только второе и четвертое",count:4))
        XCTAssertEqual(SelectedImageShareIntent.positionalSelection("Отправь только второе и четвёртое из них",from:[8,2,6,5]),[2,5])
        XCTAssertEqual(SelectedImageShareIntent.positionalSelection("send the last and the first to Sam",from:[8,6]),[6,8])
        XCTAssertEqual(SelectedImageShareIntent.positionalSelection("отправь четвертое",from:[9,5]),[])
        XCTAssertNil(SelectedImageShareIntent.positionalSelection("send the first two red pictures",from:[1,2,3]))
        XCTAssertTrue(SelectedImageShareIntent.usesSavedSelection("Отправь фото"))
        XCTAssertEqual(ScreenObjectSelection.mode("Выдели четыре самолёта"),.replace)
        XCTAssertEqual(ScreenObjectSelection.mode("Добавь еще один объект на фото"), .append)
        XCTAssertNil(ScreenObjectSelection.mode("Выдели все файлы на экране в Finder"))
    }

    @MainActor func testSelectionOrderPersistsBeyondAPageAndAcrossRestartPerChat() throws {
        let fixture = try LocalImageChat()
        defer { fixture.cleanUp() }
        let thread = UUID(), other = UUID()
        let store = PointingMemory(root:fixture.root)
        for n in 0..<9 {
            store.append(.init(kind:.rectangle,time:Date(),displayID:1,area:.zero,label:String(n),jpeg:fixture.originals[n%2]),thread:thread)
        }
        XCTAssertTrue(store.setSelection([9,1,7,5,3,6,2,4],thread:thread))
        let reopened = PointingMemory(root:fixture.root)
        XCTAssertEqual(reopened.selection(thread),[9,1,7,5,3,6,2,4])
        XCTAssertEqual(reopened.count(thread),9)
        XCTAssertTrue(reopened.selection(other).isEmpty)
        XCTAssertNotNil(reopened.thumbnail(thread:thread,number:9))
        XCTAssertNotNil(reopened.page(thread:thread,numbers:[9,1,7])?.sheet)
        reopened.setSelection([],thread:thread)
        XCTAssertTrue(PointingMemory(root:fixture.root).selection(thread).isEmpty)
        XCTAssertNotNil(reopened.observation(thread:thread,number:9))
    }

    func testParkedShortcutAndMinorHandJitterDoNotReplaceTheSelection() {
        var hold = HeldPointerMovement()
        for x in [90.0,90.5,92,89,88,91,93,90.0] { XCTAssertFalse(hold.movedTo(CGPoint(x:x,y:22))) }
        XCTAssertTrue(hold.movedTo(CGPoint(x:101,y:22)))
        XCTAssertTrue(hold.movedTo(CGPoint(x:90,y:22)))
        hold = HeldPointerMovement()
        XCTAssertFalse(hold.movedTo(CGPoint(x:101,y:22)))
    }

    @MainActor func testManualPickerAddsMultipleOriginalsAndCancelDiscardsTheNewFrames() throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let chat = try LocalImageChat(count:4)
        defer { chat.cleanUp() }
        let source = try chat.source()
        for cancel in [false,true] {
            var completed = false
            var result: Result<[PointingObservation],Error>?
            let picker = ScreenRegionPicker(language:.english) { result = $0; completed = true }
            try picker.present(screens:[(screen,source)])
            defer { if !completed { picker.cancel() } }
            let panel = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue == "DoppikoRegionPicker" })
            let view = try XCTUnwrap(panel.contentView)
            for b in chat.sourceRegions {
                let x = try XCTUnwrap(b["x"]), y = try XCTUnwrap(b["y"])
                let w = try XCTUnwrap(b["width"]), h = try XCTUnwrap(b["height"])
                for (type,px,py) in [(NSEvent.EventType.leftMouseDown,x,y),(.leftMouseUp,x+w,y+h)] {
                    let point = CGPoint(x:CGFloat(px)*view.bounds.width/CGFloat(source.width),y:CGFloat(py)*view.bounds.height/CGFloat(source.height))
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with:type,location:view.convert(point,to:nil),modifierFlags:[],timestamp:0,windowNumber:panel.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1))
                    if type == .leftMouseDown { view.mouseDown(with:event) } else { view.mouseUp(with:event) }
                }
            }
            let bar = try XCTUnwrap(view.subviews.compactMap { $0 as? NSStackView }.first)
            let button = try XCTUnwrap(bar.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.title == (cancel ? "Cancel":"Done") })
            XCTAssertTrue(button.isEnabled)
            button.performClick(nil)
            XCTAssertTrue(completed)
            if cancel { XCTAssertNil(result); continue }
            let selected = try XCTUnwrap(result).get()
            XCTAssertEqual(selected.count,chat.sourceRegions.count)
            for (item,b) in zip(selected,chat.sourceRegions) {
                let expected = try source.imageRect(b)
                XCTAssertEqual(item.area.midX,expected.midX,accuracy:1)
                XCTAssertEqual(item.area.midY,expected.midY,accuracy:1)
                let bytes = try XCTUnwrap(item.jpeg)
                let decoder = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData,nil))
                let cropped = try XCTUnwrap(CGImageSourceCreateImageAtIndex(decoder,0,nil))
                XCTAssertFalse(try GuidePatch(cropped).differs(from:GuidePatch(source.croppedImage(expected))))
            }
        }
    }

    @MainActor func testInvalidOrRepeatedObjectRectanglesCannotPartiallyReplaceASet() throws {
        let fixture = try LocalImageChat()
        defer { fixture.cleanUp() }
        let source = try fixture.source()
        let box = LocalImageChat.sourceBoxes[0]
        var near = box; near["x"] = (box["x"] ?? 0) + 3
        XCTAssertThrowsError(try ScreenObjectSelection.observations(from:[box,near],on:source,minimum:2))
        XCTAssertThrowsError(try ScreenObjectSelection.observations(from:[box],on:source,minimum:2))
        var marked = source
        marked.gestureRegions = LocalImageChat.sourceBoxes.map { b in
            .init(bounds:CGRect(x:b["x"]!,y:b["y"]!,width:b["width"]!,height:b["height"]!), samples:[], startedAt:0, endedAt:1)
        }
        XCTAssertThrowsError(try SelectedImageBatch(items:[box,near],source:marked) { _ in nil })
    }

    @MainActor func testPreviewRechecksMovedDimmedHeaderAndRejectsReplacementWindow() async throws {
        let box = CGRect(x:275,y:23,width:170,height:36)
        func frame(name: String, offset: Int, dim: Bool, windowID: CGWindowID) throws -> DesktopSnapshot {
            let data = try LocalImageChat.bitmap(720,420) { _,fill in
                fill(CGRect(x:0,y:0,width:720,height:420),dim ? NSColor(white:0.20,alpha:1) : .white)
                (name as NSString).draw(at:CGPoint(x:box.minX+3+CGFloat(offset),y:420-box.maxY+3),
                    withAttributes:[.font:NSFont.systemFont(ofSize:21),.foregroundColor:dim ? NSColor(white:0.31,alpha:1) : NSColor.black])
            }
            var f = DesktopSnapshot(jpegData:data,width:720,height:420,displayBounds:CGRect(x:0,y:0,width:720,height:420),displayID:1,cursor:.zero,trail:[],capturedAt:Date())
            f.guideWindows = [.init(id:windowID,pid:42,bounds:CGRect(x:offset,y:0,width:680,height:420),layer:0)]
            return f
        }
        let approved = try frame(name:"Test Contact",offset:0,dim:false,windowID:731)
        let evidence = ShareRecipientEvidence(name:"Test Contact",header:box,original:approved,pid:42)
        for (title,id,expected) in [("Test Contact",731,true),("Other Contact",731,false),("Test Contact",752,false)] {
            let current = try frame(name:title,offset:32,dim:true,windowID:CGWindowID(id))
            let verified = try await evidence.matches(ShareScreenEvidence(frame:current,pid:42))
            XCTAssertEqual(verified,expected)
        }
    }

    func testDictatedWallpaperAndPointingReply() {
        XCTAssertTrue(SelectedImageShareIntent.matches("Можешь отправить это изображение Марии"))
        XCTAssertTrue(SelectedImageShareIntent.isPointingReply("Ну вот, я показываю. Вот этот, вот этот и вот этот."))
        XCTAssertFalse(SelectedImageShareIntent.isPointingReply("Нет, вот этот удали"))
        XCTAssertEqual(SelectedImageShareIntent.caption("с подписью «Вид с набережной»."),"Вид с набережной")
    }

    @MainActor func testOriginalFilesRoundTripInOrderAndInvalidSelectionHasNoPartialEffects() throws {
        let fixture = try LocalImageChat()
        defer { fixture.cleanUp() }
        let memory = PointingMemory(root:nil), chat = UUID(), other = UUID()
        for bytes in fixture.originals {
            memory.append(.init(kind:.loop,time:Date(),displayID:1,area:.zero,label:"",jpeg:bytes),thread:chat)
        }
        let source = try fixture.source()
        let batch = try SelectedImageBatch(items:[["object":2],["object":1]],source:source) { memory.observation(thread:chat,number:$0)?.jpeg }
        let urls = try batch.copyFiles(to:fixture.board,root:fixture.root)
        XCTAssertEqual(try urls.map { try Data(contentsOf:$0) }, Array(fixture.originals.reversed()))
        XCTAssertEqual(fixture.board.pasteboardItems?.count,2)
        let change = fixture.board.changeCount
        for invalid: [[String:Any]] in [[["object":1],["object":7]],[["object":true]],[["object":1],["object":1]],[["x":10,"y":10,"width":1000,"height":12]]] {
            XCTAssertThrowsError(try SelectedImageBatch(items:invalid,source:source) { memory.observation(thread:chat,number:$0)?.jpeg })
        }
        XCTAssertThrowsError(try SelectedImageBatch(items:[["object":1]],source:source) { memory.observation(thread:other,number:$0)?.jpeg })
        var marked = source
        marked.gestureLoopBounds = CGRect(x:40,y:70,width:96,height:72)
        for wrong in [["x":0,"y":0,"width":680,"height":420], LocalImageChat.sourceBoxes[1]] {
            XCTAssertThrowsError(try SelectedImageBatch(items:[wrong],source:marked) { _ in nil })
        }
        XCTAssertNoThrow(try SelectedImageBatch(items:[LocalImageChat.sourceBoxes[0]],source:marked) { _ in nil })
        XCTAssertEqual(change,fixture.board.changeCount)
    }
}

/// A private pasteboard and a local rendering of a chat. Only actual pasted file bytes can appear in its preview or outgoing history.
@MainActor final class LocalImageChat {
    static let search = ["x":14,"y":20,"width":125,"height":36]
    static let result = ["x":14,"y":85,"width":170,"height":36]
    static let header = ["x":385,"y":23,"width":170,"height":36]
    static let captionBox = ["x":192,"y":298,"width":290,"height":38]
    var attachmentCaption: String?
    var sentCaption: String?
    static let composer = ["x":232,"y":368,"width":100,"height":40]
    static let send = ["x":516,"y":296,"width":84,"height":38]
    static let sourceBoxes = [["x":40,"y":70,"width":96,"height":72],["x":270,"y":130,"width":96,"height":72]]
    static let preview = [["x":188,"y":135,"width":96,"height":72],["x":306,"y":135,"width":96,"height":72]]
    static let outgoing = [["x":405,"y":216,"width":96,"height":72],["x":511,"y":216,"width":96,"height":72]]
    var recipientAfterPaste: String?
    var recipient = "Test Contact"
    var requiresDiscard = false
    var awaitingDiscard = false
    var searchTerm = ""
    var navigation: [String] = []
    var duplicateSearchResult = false
    var forwardsClicks = true
    let board = NSPasteboard.withUniqueName()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-test-" + UUID().uuidString)
    let originals: [Data]
    var preview: [Data] = []
    var outgoing: [Data] = []
    var sendClicks = 0, pasteCount = 0
    var sourceRegions: [[String:Int]] { Self.sourceBoxes + [["x":470,"y":70,"width":96,"height":72],["x":460,"y":190,"width":96,"height":72], ["x":140,"y":255,"width":96,"height":72]].prefix(max(0,originals.count-2)) }
    var previewRegions: [[String:Int]] { Self.preview + [["x":424,"y":135,"width":96,"height":72],["x":536,"y":135,"width":96,"height":72], ["x":65,"y":135,"width":96,"height":72]].prefix(max(0,originals.count-2)) }
    var outgoingRegions: [[String:Int]] { Self.outgoing + [["x":193,"y":216,"width":96,"height":72],["x":299,"y":216,"width":96,"height":72], ["x":60,"y":216,"width":96,"height":72]].prefix(max(0,originals.count-2)) }
    var reverseGallery = false
    init(count: Int = 2) throws {
        originals = try [NSColor.systemOrange,NSColor.systemBlue,NSColor.systemGreen,NSColor.systemPurple,NSColor.systemPink].prefix(count).enumerated().map { index, color in
            try Self.bitmap(96,72) { _, fill in
                fill(NSRect(x:0,y:0,width:96,height:72),color)
                for n in 0..<3 { fill(NSRect(x:CGFloat(n*26+9),y:CGFloat(5+(index+1)*n*5),width:17,height:60),.darkGray) }
            }
        }
    }
    func cleanUp() {
        let staged = (board.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL])?.first?.deletingLastPathComponent()
        let container = FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-Selected-Images",isDirectory:true)
        if let staged, staged.deletingLastPathComponent().standardizedFileURL == container.standardizedFileURL { try? FileManager.default.removeItem(at:staged) }
        board.releaseGlobally()
        try? FileManager.default.removeItem(at:root)
    }
    static func bitmap(_ w: Int, _ h: Int, _ draw: (NSGraphicsContext,(CGRect,NSColor)->Void)->Void) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:w,pixelsHigh:h,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep:rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        draw(context) { r,c in
            c.setFill(); NSBezierPath(rect:CGRect(x:r.minX,y:CGFloat(h)-r.maxY,width:r.width,height:r.height)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using:.png,properties:[:]))
    }
    func source() throws -> DesktopSnapshot { try frame(source:true) }
    func frame(source: Bool = false) throws -> DesktopSnapshot {
        let w = 680, h = 420
        let png = try Self.bitmap(w,h) { _, fill in
            fill(CGRect(x:0,y:0,width:w,height:h),.white)
            let content: [([String:Int],Data)] = source ? Array(zip(sourceRegions,originals)) : Array(zip(previewRegions,reverseGallery ? Array(preview.reversed()) : preview)) + Array(zip(outgoingRegions,outgoing))
            func cocoa(_ b: [String:Int]) -> CGRect { CGRect(x:b["x"]!,y:h-b["y"]!-b["height"]!,width:b["width"]!,height:b["height"]!) }
            for (bounds,data) in content { NSImage(data:data)?.draw(in:cocoa(bounds)) }
            func label(_ s: String, _ b: [String:Int]) {
                (s as NSString).draw(in:cocoa(b).insetBy(dx:3,dy:3),withAttributes:[.font:NSFont.systemFont(ofSize:21),.foregroundColor:NSColor.black])
            }
            if !source {
                label("Search",Self.search)
                if !searchTerm.isEmpty {
                    label(searchTerm,Self.result)
                    if duplicateSearchResult { label(searchTerm,["x":14,"y":145,"width":170,"height":36]) }
                }
                if !preview.isEmpty { label(attachmentCaption ?? (requiresDiscard ? "4 медиа" : "Caption"),Self.captionBox) } else if let sentCaption { label(sentCaption,Self.captionBox) }
                label(recipient,Self.header)
                if preview.isEmpty { label("Message",Self.composer) } else { label(awaitingDiscard ? "Discard" : "Send",Self.send) }
            }
        }
        return .init(jpegData:png,width:w,height:h,displayBounds:CGRect(x:0,y:0,width:w,height:h),displayID:1,cursor:.zero,trail:[],capturedAt:Date())
    }
    var host: SelectedImageDelivery.Messenger {
        .init(pid:42,capture:{ try self.frame() },perform:{ command,_ in
            if command["action"] as? String == "type", let name = command["text"] as? String {
                if !self.preview.isEmpty { self.attachmentCaption = name; return }
                self.searchTerm = name
                self.navigation.append("search " + name)
            } else if let x = command["x"] as? CGFloat, let y = command["y"] as? CGFloat,
                      x < 185, (85...121).contains(y), !self.searchTerm.isEmpty {
                self.recipient = self.searchTerm; self.searchTerm = ""
                self.navigation.append("open " + self.recipient)
            } else if command["keys"] as? [String] == ["escape"] {
                self.navigation.append("dismiss")
                if self.requiresDiscard { self.awaitingDiscard = true } else { self.preview = []; self.attachmentCaption = nil }
            } else if command["keys"] as? [String] == ["cmd","v"] {
                if let next = self.recipientAfterPaste { self.recipient = next }
                self.pasteCount += 1
                let urls = try XCTUnwrap(self.board.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL])
                self.preview = try urls.map { try Data(contentsOf:$0) }
            } else if let x = command["x"] as? CGFloat, let y = command["y"] as? CGFloat, x > 515, y > 295 {
                if self.awaitingDiscard { self.awaitingDiscard = false; self.preview = []; self.attachmentCaption = nil; return }
                self.sendClicks += 1
                if self.forwardsClicks { self.outgoing = self.preview; self.preview = []; self.sentCaption = self.attachmentCaption }
            }
        },afterApproval:{},pasteboard:board)
    }
}
