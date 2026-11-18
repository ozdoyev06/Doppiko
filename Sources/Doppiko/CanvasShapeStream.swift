import Foundation

/// Only complete, validated shapes from a create call may be previewed. The
/// terminal response remains the sole authority for changing a document.
struct CanvasShapeStream {
    private var buffer = Data()
    private var depth = 0
    private var quoted = false
    private var escaped = false
    private var disabled = false

    mutating func consume(_ delta: String) -> [CanvasShape]? {
        guard !disabled else { return nil }
        guard buffer.count + delta.utf8.count <= 96_000 else {
            disabled = true
            buffer.removeAll()
            return nil
        }
        var candidate: Int?
        for byte in delta.utf8 {
            buffer.append(byte)
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
                continue
            }
            switch byte {
            case 34: quoted = true
            case 91, 123: depth += 1
            case 93, 125:
                depth -= 1
                if byte == 125 && depth == 2 { candidate = buffer.count }
            default: break
            }
        }
        guard let candidate else { return nil }
        var prefix = Data(buffer.prefix(candidate))
        prefix.append(contentsOf: [93, 125])
        guard let json = try? JSONSerialization.jsonObject(with: prefix) as? [String: Any],
              json["action"] as? String == "create" else { return nil }
        return try? CanvasShape.parseBatch(json["shapes"])
    }
}
