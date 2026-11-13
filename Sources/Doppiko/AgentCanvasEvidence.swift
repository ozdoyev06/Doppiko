import Foundation

struct AgentExecutedToolObservation {
    let tool: String
    let summary: String
    let progress: Bool
    let succeeded: Bool
    let surface: String?
    let revision: Int?
    let step: Int?
}

/// An owned document render, not a screenshot of whichever window is in front.
/// Retained until that document revision changes, including bookkeeping rounds.
struct AgentCanvasEvidence {
    let revision: Int
    let pngData: Data
    let shapeCount: Int

    var dataURL: String { "data:image/png;base64," + pngData.base64EncodedString() }

    func message(windowVisible: Bool) -> [String: Any] {
        let state: [String: Any] = ["surface": "canvas", "revision": revision,
            "width": 1000, "height": 700, "shapeCount": shapeCount,
            "windowVisible": windowVisible, "imageSource": "owned_canvas_document",
            "exported": false]
        let json = (try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return ["role": "user", "content": [
            ["type": "input_text", "text": "CURRENT DRAWING DOCUMENT. This attached render is authoritative for artwork verification even if its window is minimized, hidden or covered. Window visibility does not remove this image. It is not the Mac desktop. Use canvas_action inspect/reveal for the existing document; do not recreate or clear it to make it visible. Canvas coordinates are 1000x700, never desktop_action coordinates. Quoted document metadata follows:\n" + json],
            ["type": "input_image", "image_url": dataURL, "detail": "original"]]]
    }
}
