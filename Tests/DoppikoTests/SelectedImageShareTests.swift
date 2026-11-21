import AppKit
import XCTest
@testable import Doppiko

final class SelectedImageShareTests: XCTestCase {
    @MainActor func testDescribingASelectionDoesNotTurnSendingIntoDrawing() {
        for text in ["Отправь выделенные мной здания человеку", "Я обвёл два здания на обоях, перешлите их в Telegram",
                     "Сфотографировать вот это здание и в телеграме вот этот скриншот здания отправить",
                     "Я показываю вот это здание, вот это здание и вот это здание. Отправьте их Ольге",
                     "Не рисуй, отправь эти картинки Анне", "Send Alice the buildings I circled", "Share these two images in Telegram",
                     "Please forward the selected drawing to Sam"] {
            XCTAssertTrue(SelectedImageShareIntent.matches(text),text)
            XCTAssertFalse(AppModel.requestCreatesDrawing(text),text)
        }
        for text in ["Нарисуй здание и отправь его", "Покажи здания на экране", "Отправь текст о выделенных зданиях",
                     "Не отправляй выделенные картинки", "Как отправить скриншот?", "Я уже отправил снимок",
                     "Draw a building and send it to Mary","Send the names of the buildings I selected","Don't send the screenshots"] {
            XCTAssertFalse(SelectedImageShareIntent.matches(text),text)
        }
        XCTAssertTrue(SelectedImageShareIntent.matches("Отправь их Анне",hasPointerSelection:true))
        XCTAssertEqual(SelectedImageShareIntent.minimumCount("Вот это здание и вот это здание отправь Тиму"),2)
        XCTAssertEqual(SelectedImageShareIntent.minimumCount("Отправь четыре здания Тиму"),4)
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
    static let header = ["x":275,"y":23,"width":170,"height":36]
    static let composer = ["x":235,"y":368,"width":160,"height":40]
    static let send = ["x":516,"y":296,"width":84,"height":38]
    static let sourceBoxes = [["x":40,"y":70,"width":96,"height":72],["x":270,"y":130,"width":96,"height":72]]
    static let preview = [["x":188,"y":135,"width":96,"height":72],["x":306,"y":135,"width":96,"height":72]]
    static let outgoing = [["x":405,"y":216,"width":96,"height":72],["x":511,"y":216,"width":96,"height":72]]
    var recipient = "Test Contact"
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
    init() throws {
        originals = try [NSColor.systemOrange,NSColor.systemBlue].enumerated().map { index, color in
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
            let content: [([String:Int],Data)] = source ? Array(zip(Self.sourceBoxes,originals)) : Array(zip(Self.preview,preview)) + Array(zip(Self.outgoing,outgoing))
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
                label(recipient,Self.header)
                if preview.isEmpty { label("Message",Self.composer) } else { label("Send",Self.send) }
            }
        }
        return .init(jpegData:png,width:w,height:h,displayBounds:CGRect(x:0,y:0,width:w,height:h),displayID:1,cursor:.zero,trail:[],capturedAt:Date())
    }
    var host: SelectedImageDelivery.Messenger {
        .init(pid:42,capture:{ try self.frame() },perform:{ command,_ in
            if command["action"] as? String == "type", let name = command["text"] as? String {
                self.searchTerm = name
                self.navigation.append("search " + name)
            } else if let x = command["x"] as? CGFloat, let y = command["y"] as? CGFloat,
                      x < 185, (85...121).contains(y), !self.searchTerm.isEmpty {
                self.recipient = self.searchTerm; self.searchTerm = ""
                self.navigation.append("open " + self.recipient)
            } else if command["keys"] as? [String] == ["cmd","v"] {
                self.pasteCount += 1
                let urls = try XCTUnwrap(self.board.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL])
                self.preview = try urls.map { try Data(contentsOf:$0) }
            } else if let x = command["x"] as? CGFloat, let y = command["y"] as? CGFloat, x > 515, y > 295 {
                self.sendClicks += 1
                if self.forwardsClicks { self.outgoing = self.preview; self.preview = [] }
            }
        },afterApproval:{},pasteboard:board)
    }
}
