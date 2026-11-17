import AppKit
import XCTest
@testable import Doppiko

final class DrawingWorkspaceTests: XCTestCase {
    @MainActor
    func testCanvasPublishesAndPaintsItsNibWithoutIncludingItInTheSavedArtwork() async throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || DoppikoUserProfile.load().motion.reducesMotion
            || UserDefaults.standard.bool(forKey: "doppiko.reducedMotion"), "Explicit Reduce Motion disables animated ink")
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        defer { NSApp.setActivationPolicy(policy) }
        let workspace = DrawingWorkspace(), title = "Nib fixture " + UUID().uuidString
        var samples = 0
        workspace.onCursorUpdate = { if $0 != nil { samples += 1 } }
        defer {
            if let window = NSApp.windows.first(where: { $0.title == "Doppiko — " + title }) {
                window.delegate = nil; window.orderOut(nil); window.close()
            }
        }
        let shapes: [[String: Any]] = (0..<8).map { index in
            ["type": "ellipse", "x": 40 + index * 100, "y": 100, "width": 90, "height": 180, "stroke": "#161616"]
        }
        _ = try await workspace.perform(["action": "create", "title": title, "shapes": shapes])
        XCTAssertGreaterThan(samples, 0, "A nonempty animated document must publish a moving nib")
        XCTAssertGreaterThan(workspace.renderedCursorFrames, 0, "The nib must actually be painted inside the document view")
        XCTAssertEqual(try workspace.snapshotPNGData(), try CanvasSnapshotRenderer.pngData(for: CanvasShape.parseBatch(shapes)),
                       "The presentation cursor must never be exported as artwork")
    }

    @MainActor
    func testDocumentSnapshotIsOpaqueAndUsesTopLeftCoordinatesWithoutAWindow() throws {
        let top = try rectangle(x: 20, y: 30, fill: "#E02030")
        let bottom = try rectangle(x: 820, y: 560, fill: "#2040D0")
        let png = try CanvasSnapshotRenderer.pngData(for: [top, bottom])
        let image = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(image.pixelsWide, 1000)
        XCTAssertEqual(image.pixelsHigh, 700)
        assertColor(image, x: 60, y: 60, red: 224, green: 32, blue: 48)
        assertColor(image, x: 860, y: 600, red: 32, green: 64, blue: 208)
        assertColor(image, x: 60, y: 600, red: 255, green: 255, blue: 255)
    }

    @MainActor
    func testEmptyOrMissingCreateDoesNotOpenDocumentAndValidCreateCanFollow() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Rejected empty canvas " + UUID().uuidString
        let rejectedRequests: [[String: Any]] = [
            ["action": "create", "title": title],
            ["action": "create", "title": title, "shapes": []]
        ]
        for arguments in rejectedRequests {
            do {
                _ = try await workspace.perform(arguments)
                XCTFail("A create request needs a nonempty first batch")
            } catch {
                XCTAssertEqual(error as? CanvasValidationError, .invalid("shapes must contain 1–48 items."))
            }
            XCTAssertFalse(workspace.hasDocument)
            XCTAssertFalse(workspace.isVisible)
            XCTAssertEqual(workspace.revision, 0)
            XCTAssertEqual(workspace.shapeCount, 0)
            XCTAssertThrowsError(try workspace.snapshotPNGData())
            XCTAssertFalse(NSApp.windows.contains { $0.title == "Doppiko — " + title })
        }

        _ = try await workspace.perform(["action": "create", "title": title, "shapes": [
            ["type": "rect", "x": 20, "y": 30, "width": 100, "height": 100, "fill": "#E02030"]
        ]])
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Doppiko — " + title })
        defer { window.delegate = nil; window.orderOut(nil); window.close() }
        XCTAssertTrue(workspace.hasDocument)
        XCTAssertEqual(workspace.revision, 1)
        XCTAssertEqual(workspace.shapeCount, 1)
        let image = try XCTUnwrap(NSBitmapImageRep(data: workspace.snapshotPNGData()))
        assertColor(image, x: 60, y: 60, red: 224, green: 32, blue: 48)
    }

    @MainActor
    func testRejectedCreatePreservesExistingDocumentTitleRevisionAndHiddenWindow() async throws {
        _ = NSApplication.shared
        let workspace = DrawingWorkspace()
        let title = "Preserved canvas " + UUID().uuidString
        let shape: [String: Any] = ["type": "rect", "x": 20, "y": 30,
                                    "width": 100, "height": 100, "fill": "#E02030"]
        _ = try await workspace.perform(["action": "create", "title": title, "shapes": [shape]])
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Doppiko — " + title })
        defer { window.delegate = nil; window.orderOut(nil); window.close() }
        let before = try workspace.snapshotPNGData()
        window.orderOut(nil)
        var invalidShape = shape
        invalidShape["x"] = -1
        let rejectedRequests: [[String: Any]] = [
            ["action": "create", "title": "Must not replace the title"],
            ["action": "create", "title": "Must not replace the title", "shapes": []],
            ["action": "create", "title": "Must not replace the title", "shapes": [shape, invalidShape]]
        ]
        for arguments in rejectedRequests {
            do {
                _ = try await workspace.perform(arguments)
                XCTFail("An invalid first batch must not replace existing artwork")
            } catch {
                XCTAssertNotNil(error as? CanvasValidationError)
            }
            XCTAssertTrue(workspace.hasDocument)
            XCTAssertFalse(workspace.isVisible, "A rejected operation must not reveal or change the window")
            XCTAssertEqual(window.title, "Doppiko — " + title)
            XCTAssertEqual(workspace.revision, 1)
            XCTAssertEqual(workspace.shapeCount, 1)
            XCTAssertEqual(try workspace.snapshotPNGData(), before)
            let result = try await workspace.perform(["action": "inspect"])
            let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
            XCTAssertEqual(metadata["title"] as? String, title)
            XCTAssertEqual(metadata["revision"] as? Int, 1)
            XCTAssertEqual(metadata["shapeCount"] as? Int, 1)
        }
    }

    @MainActor
    func testMinimizedDocumentStillRendersAndNextOperationRevealsIt() async throws {
        let application = NSApplication.shared
        let previousPolicy = application.activationPolicy()
        // XCTest is a command-line host. Match the shipping application's
        // regular activation policy so Dock can complete native minimization.
        XCTAssertTrue(application.setActivationPolicy(.regular))
        defer { _ = application.setActivationPolicy(previousPolicy) }
        let workspace = DrawingWorkspace()
        XCTAssertFalse(workspace.hasDocument)
        XCTAssertThrowsError(try workspace.snapshotPNGData())
        let title = "Synthetic canvas " + UUID().uuidString
        _ = try await workspace.perform(["action": "create", "title": title, "shapes": [
            ["type": "rect", "x": 20, "y": 30, "width": 100, "height": 100, "fill": "#E02030"]
        ]])
        XCTAssertEqual(workspace.revision, 1)
        let initial = try workspace.snapshotPNGData()
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Doppiko — " + title })
        defer {
            window.delegate = nil
            window.orderOut(nil)
            window.close()
        }
        XCTAssertTrue(window.collectionBehavior.contains(.primary))
        XCTAssertTrue(window.collectionBehavior.contains(.moveToActiveSpace))
        _ = try await workspace.perform(["action": "add", "shapes": [
            ["type": "rect", "x": 820, "y": 560, "width": 100, "height": 100, "fill": "#2040D0"]
        ]])
        XCTAssertEqual(workspace.revision, 2)
        XCTAssertEqual(workspace.shapeCount, 2)
        let before = try workspace.snapshotPNGData()
        XCTAssertNotEqual(before, initial)
        window.orderOut(nil)
        XCTAssertFalse(workspace.isVisible)
        XCTAssertTrue(workspace.hasDocument)
        XCTAssertEqual(try workspace.snapshotPNGData(), before)
        _ = try await workspace.perform(["action": "inspect"])
        XCTAssertFalse(workspace.isVisible)
        XCTAssertEqual(workspace.revision, 2)

        _ = try await workspace.perform(["action": "reveal"])
        XCTAssertTrue(workspace.isVisible)
        XCTAssertEqual(workspace.revision, 2)

        let minimized = expectation(forNotification: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertFalse(workspace.windowShouldClose(window))
        await fulfillment(of: [minimized], timeout: 3)
        XCTAssertTrue(window.isMiniaturized)
        XCTAssertFalse(workspace.isVisible)
        XCTAssertTrue(workspace.hasDocument)
        XCTAssertEqual(try workspace.snapshotPNGData(), before)
        _ = try await workspace.perform(["action": "inspect"])
        XCTAssertTrue(window.isMiniaturized)
        XCTAssertEqual(workspace.revision, 2)

        let restored = expectation(forNotification: NSWindow.didDeminiaturizeNotification, object: window)
        _ = try await workspace.perform(["action": "undo"])
        await fulfillment(of: [restored], timeout: 3)
        let result = try await workspace.perform(["action": "inspect"])
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        XCTAssertFalse(window.isMiniaturized)
        XCTAssertTrue(workspace.isVisible)
        XCTAssertEqual(workspace.shapeCount, 1)
        XCTAssertEqual(workspace.revision, 3)
        XCTAssertEqual(try workspace.snapshotPNGData(), initial, "Undo must restore the exact prior document render")
        XCTAssertEqual(metadata["minimized"] as? Bool, false)
        XCTAssertEqual(metadata["verificationImageSource"] as? String, "canvas_document")
        XCTAssertEqual(metadata["revision"] as? Int, 3)
        _ = try await workspace.perform(["action": "clear"])
        XCTAssertEqual(workspace.shapeCount, 0)
        XCTAssertEqual(workspace.revision, 4)
        let cleared = try workspace.snapshotPNGData()
        _ = try await workspace.perform(["action": "clear"])
        XCTAssertEqual(workspace.revision, 4, "Clearing an empty document must keep cached evidence valid.")
        XCTAssertEqual(try workspace.snapshotPNGData(), cleared)

        _ = try await workspace.perform(["action": "add", "shapes": [
            ["type": "rect", "x": 20, "y": 30, "width": 100, "height": 100, "fill": "#E02030"]
        ]])
        XCTAssertEqual(workspace.revision, 5)
        let clearButton = try XCTUnwrap(buttons(in: window.contentView).first {
            $0.action == NSSelectorFromString("clearAction")
        })
        XCTAssertTrue(clearButton.isEnabled)
        let clearAction = try XCTUnwrap(clearButton.action)
        XCTAssertTrue(NSApp.sendAction(clearAction, to: clearButton.target, from: clearButton))
        XCTAssertEqual(workspace.revision, 6)
        XCTAssertEqual(workspace.shapeCount, 0)
        let undoButton = try XCTUnwrap(buttons(in: window.contentView).first {
            $0.action == NSSelectorFromString("undoAction")
        })
        XCTAssertTrue(undoButton.isEnabled)
        let undoAction = try XCTUnwrap(undoButton.action)
        XCTAssertTrue(NSApp.sendAction(undoAction, to: undoButton.target, from: undoButton))
        XCTAssertEqual(workspace.revision, 7, "Toolbar changes must invalidate the cached image too.")
        XCTAssertEqual(workspace.shapeCount, 1)
        XCTAssertEqual(try workspace.snapshotPNGData(), initial)
    }

    private func rectangle(x: Double, y: Double, fill: String) throws -> CanvasShape {
        try CanvasShape(["type": "rect", "x": x, "y": y, "width": 100,
                         "height": 100, "fill": fill])
    }

    @MainActor
    private func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        return (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
    }

    private func assertColor(_ image: NSBitmapImageRep, x: Int, y: Int,
                             red: Int, green: Int, blue: Int,
                             file: StaticString = #filePath, line: UInt = #line) {
        // colorAt creates a device-color NSColor; converting that again can
        // apply the display profile. Inspect the actual encoded PNG samples.
        guard image.samplesPerPixel == 4 else {
            XCTFail("Expected an RGBA document snapshot.", file: file, line: line)
            return
        }
        var pixel = [Int](repeating: 0, count: 4)
        image.getPixel(&pixel, atX: x, y: y)
        XCTAssertEqual(pixel, [red, green, blue, 255], file: file, line: line)
    }
}
