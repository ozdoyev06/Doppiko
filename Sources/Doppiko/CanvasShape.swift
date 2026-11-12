import CoreFoundation
import Foundation

enum CanvasValidationError: LocalizedError, Equatable {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return "Drawing canvas: " + message }
    }
}

/// A deliberately small vector format. Coordinates always refer to the same
/// 1000 × 700 document, independently of window size and display scale.
struct CanvasShape: Equatable {
    enum Kind: String { case rect, ellipse, path, text }
    struct Point: Equatable { let x: Double; let y: Double }
    struct Color: Equatable {
        let hex: String
        var rgb: (Double, Double, Double) {
            let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
            return (Double((value >> 16) & 255) / 255,
                    Double((value >> 8) & 255) / 255,
                    Double(value & 255) / 255)
        }
        static let ink = Color(hex: "#161616")
    }

    static let width = 1000.0
    static let height = 700.0
    let kind: Kind
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let points: [Point]
    let closed: Bool
    let fill: Color?
    let stroke: Color?
    let strokeWidth: Double
    let text: String
    let fontSize: Double

    static func parseBatch(_ value: Any?) throws -> [CanvasShape] {
        guard let values = value as? [Any], !values.isEmpty, values.count <= 48 else {
            throw CanvasValidationError.invalid("shapes must contain 1–48 items.")
        }
        return try values.map {
            guard let object = $0 as? [String: Any] else {
                throw CanvasValidationError.invalid("Each shape must be an object.")
            }
            return try CanvasShape(object)
        }
    }

    init(_ object: [String: Any]) throws {
        guard let rawKind = object["type"] as? String, let kind = Kind(rawValue: rawKind) else {
            throw CanvasValidationError.invalid("type must be rect, ellipse, path or text.")
        }
        self.kind = kind
        let fill = try Self.color(object["fill"], field: "fill")
        let stroke = try Self.color(object["stroke"], field: "stroke")
        self.strokeWidth = try Self.number(object["strokeWidth"] ?? object["lineWidth"] ?? 3, field: "strokeWidth", in: 1...12)
        self.fill = kind == .text && fill == nil && object["fill"] == nil ? .ink : fill
        self.stroke = kind != .text && stroke == nil && object["stroke"] == nil && fill == nil ? .ink : stroke

        if kind == .path {
            guard let values = object["points"] as? [Any], (2...96).contains(values.count) else {
                throw CanvasValidationError.invalid("A path needs 2–96 points.")
            }
            points = try values.map { value in
                if let pair = value as? [Any], pair.count == 2 {
                    return Point(x: try Self.number(pair[0], field: "point x", in: 0...Self.width),
                                 y: try Self.number(pair[1], field: "point y", in: 0...Self.height))
                }
                if let pair = value as? [String: Any] {
                    return Point(x: try Self.number(pair["x"], field: "point x", in: 0...Self.width),
                                 y: try Self.number(pair["y"], field: "point y", in: 0...Self.height))
                }
                throw CanvasValidationError.invalid("Each path point needs x and y.")
            }
            if let value = object["closed"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw CanvasValidationError.invalid("closed must be a boolean.")
                }
                closed = number.boolValue
            } else { closed = false }
            x = 0; y = 0; width = 0; height = 0; text = ""; fontSize = 16
        } else {
            points = []; closed = true
            x = try Self.number(object["x"], field: "x", in: 0...Self.width)
            y = try Self.number(object["y"], field: "y", in: 0...Self.height)
            if kind == .text {
                guard let value = object["text"] as? String,
                      !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      value.count <= 240, value.components(separatedBy: "\n").count <= 6,
                      !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }) else {
                    throw CanvasValidationError.invalid("Text needs 1–240 printable characters and at most six lines.")
                }
                text = value
                fontSize = try Self.number(object["fontSize"] ?? 24, field: "fontSize", in: 8...96)
                guard x < Self.width, y + fontSize <= Self.height else {
                    throw CanvasValidationError.invalid("Text must start inside the canvas.")
                }
                width = Self.width - x; height = Self.height - y
            } else {
                text = ""; fontSize = 16
                width = try Self.number(object["width"], field: "width", in: 0.5...Self.width)
                height = try Self.number(object["height"], field: "height", in: 0.5...Self.height)
                guard x + width <= Self.width, y + height <= Self.height else {
                    throw CanvasValidationError.invalid("Shape bounds must remain inside 1000 × 700.")
                }
            }
        }
        guard self.fill != nil || self.stroke != nil else {
            throw CanvasValidationError.invalid("A shape needs a visible fill or stroke.")
        }
    }

    private static func number(_ value: Any?, field: String, in range: ClosedRange<Double>) throws -> Double {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
            throw CanvasValidationError.invalid(field + " must be a number.")
        }
        let number = value.doubleValue
        guard number.isFinite, range.contains(number) else {
            throw CanvasValidationError.invalid(field + " is outside the supported range.")
        }
        return number
    }

    private static func color(_ value: Any?, field: String) throws -> Color? {
        guard let value else { return nil }
        guard let string = value as? String else {
            throw CanvasValidationError.invalid(field + " must be #RRGGBB or none.")
        }
        if string == "none" { return nil }
        guard string.count == 7, string.first == "#",
              string.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw CanvasValidationError.invalid(field + " must be #RRGGBB or none.")
        }
        return Color(hex: string.uppercased())
    }
}

struct CanvasDocument {
    private(set) var shapes: [CanvasShape] = []
    private var history: [[CanvasShape]] = []
    var canUndo: Bool { !history.isEmpty }

    mutating func replace(with shapes: [CanvasShape]) throws {
        guard shapes.count <= 48 else {
            throw CanvasValidationError.invalid("A new drawing supports at most 48 initial shapes.")
        }
        guard shapes != self.shapes else { return }
        remember(); self.shapes = shapes
    }

    mutating func add(_ shapes: [CanvasShape]) throws {
        guard !shapes.isEmpty, shapes.count <= 48, self.shapes.count + shapes.count <= 768 else {
            throw CanvasValidationError.invalid("Document supports 768 shapes, added in batches of at most 48.")
        }
        remember()
        self.shapes.append(contentsOf: shapes)
    }

    mutating func clear() {
        guard !shapes.isEmpty else { return }
        remember(); shapes = []
    }

    @discardableResult mutating func undo() -> Bool {
        guard let previous = history.popLast() else { return false }
        shapes = previous; return true
    }

    private mutating func remember() {
        history.append(shapes)
        if history.count > 32 { history.removeFirst() }
    }
}
