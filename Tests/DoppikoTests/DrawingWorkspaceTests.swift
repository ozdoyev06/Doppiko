import AppKit
import XCTest
@testable import Doppiko

final class DrawingWorkspaceTests: XCTestCase {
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
        _ = try await workspace.perform(["action": "create", "title": title, "shapes": []])
        XCTAssertEqual(workspace.revision, 1)
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Doppiko — " + title })
        defer {
            window.delegate = nil
            window.orderOut(nil)
            window.close()
        }
        XCTAssertTrue(window.collectionBehavior.contains(.primary))
        XCTAssertTrue(window.collectionBehavior.contains(.moveToActiveSpace))
        _ = try await workspace.perform(["action": "add", "shapes": [
            ["type": "rect", "x": 20, "y": 30, "width": 100, "height": 100, "fill": "#E02030"]
        ]])
        XCTAssertEqual(workspace.revision, 2)
        let before = try workspace.snapshotPNGData()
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
        XCTAssertEqual(workspace.shapeCount, 0)
        XCTAssertEqual(workspace.revision, 3)
        XCTAssertEqual(metadata["minimized"] as? Bool, false)
        XCTAssertEqual(metadata["verificationImageSource"] as? String, "canvas_document")
        XCTAssertEqual(metadata["revision"] as? Int, 3)
        _ = try await workspace.perform(["action": "clear"])
        XCTAssertEqual(workspace.revision, 3, "Clearing an empty document must keep cached evidence valid.")

        _ = try await workspace.perform(["action": "add", "shapes": [
            ["type": "rect", "x": 20, "y": 30, "width": 100, "height": 100, "fill": "#E02030"]
        ]])
        XCTAssertEqual(workspace.revision, 4)
        let clearButton = try XCTUnwrap(buttons(in: window.contentView).first {
            $0.action == NSSelectorFromString("clearAction")
        })
        XCTAssertTrue(clearButton.isEnabled)
        let clearAction = try XCTUnwrap(clearButton.action)
        XCTAssertTrue(NSApp.sendAction(clearAction, to: clearButton.target, from: clearButton))
        XCTAssertEqual(workspace.revision, 5)
        XCTAssertEqual(workspace.shapeCount, 0)
        let undoButton = try XCTUnwrap(buttons(in: window.contentView).first {
            $0.action == NSSelectorFromString("undoAction")
        })
        XCTAssertTrue(undoButton.isEnabled)
        let undoAction = try XCTUnwrap(undoButton.action)
        XCTAssertTrue(NSApp.sendAction(undoAction, to: undoButton.target, from: undoButton))
        XCTAssertEqual(workspace.revision, 6, "Toolbar changes must invalidate the cached image too.")
        XCTAssertEqual(workspace.shapeCount, 1)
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
