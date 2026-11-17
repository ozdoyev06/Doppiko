import Foundation
import XCTest
@testable import Doppiko

final class AICursorPreferencesTests: XCTestCase {
    func testMissingOrUnknownFieldsUseCurrentVisualDefaults() throws {
        for json in ["{}", "{\"style\":\"future-style\",\"size\":\"future-size\",\"controlMode\":\"automatic\"}",
                     "{\"controlMode\":false,\"showsCaptions\":null}"] {
            let preferences = try JSONDecoder().decode(AICursorPreferences.self, from: Data(json.utf8))
            XCTAssertEqual(preferences.controlMode, .assistant)
            XCTAssertEqual(preferences.style, .cursor)
            XCTAssertEqual(preferences.size, .medium)
            XCTAssertTrue(preferences.showsCaptions)
        }
        XCTAssertEqual(AICursorPreferences().controlMode, .assistant)
    }

    func testAnExplicitSystemAppearanceRemainsSelectableAndRoundTrips() throws {
        let explicit = AICursorPreferences(style: .dot, size: .large, showsCaptions: false, controlMode: .system)
        XCTAssertEqual(try JSONDecoder().decode(AICursorPreferences.self, from: JSONEncoder().encode(explicit)), explicit)
        XCTAssertFalse(explicit.showsAssistantPointer)
        XCTAssertTrue(explicit.usesSystemInput)
    }

    func testLegacyIndependentModeMigratesWithoutLosingVisualPreferences() throws {
        let json = #"{"style":"dot","size":"large","showsCaptions":false,"controlMode":"independent"}"#
        let preferences = try JSONDecoder().decode(AICursorPreferences.self, from: Data(json.utf8))
        XCTAssertEqual(preferences, .init(style: .dot, size: .large, showsCaptions: false, controlMode: .assistant))
        XCTAssertTrue(preferences.showsAssistantPointer)
        XCTAssertTrue(preferences.usesSystemInput)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any])
        XCTAssertEqual(saved["controlMode"] as? String, "assistant")

        let legacy = AICursorPreferences(controlMode: .independent)
        XCTAssertEqual(legacy.controlMode, .assistant)
        let decodedMode = try JSONDecoder().decode(AICursorControlMode.self, from: Data(#""independent""#.utf8))
        XCTAssertEqual(decodedMode, .assistant)
    }

    func testEveryVisibleAppearanceKeepsNativeClickDragScrollAndKeyboardInput() {
        XCTAssertEqual(AICursorControlMode.allCases, [.assistant, .system])
        for mode in AICursorControlMode.allCases + [.independent] {
            XCTAssertTrue(mode.usesSystemInput,
                          "A visual cursor must never fall back to the old AX-only input limitations")
        }
        XCTAssertTrue(AICursorControlMode.independent.showsAssistantPointer)
        XCTAssertEqual(AICursorControlMode.independent.normalized, .assistant)
    }

    func testAppearanceSizeAndCaptionsRoundTripInBothModes() throws {
        for mode in AICursorControlMode.allCases {
            for style in AICursorStyle.allCases {
                for size in AICursorSize.allCases {
                    for captions in [false, true] {
                        let original = AICursorPreferences(style: style, size: size, showsCaptions: captions, controlMode: mode)
                        let restored = try JSONDecoder().decode(AICursorPreferences.self, from: JSONEncoder().encode(original))
                        XCTAssertEqual(restored, original)
                    }
                }
            }
        }
    }

    func testCaptionChangesAndMonitorEdgesNeverDisplaceTheActualVirtualTip() {
        let displays = [CGRect(x: 0, y: 0, width: 1440, height: 900),
                        CGRect(x: -1920, y: -320, width: 1920, height: 1080)]
        for display in displays {
            for point in [CGPoint(x: display.minX + 2, y: display.minY + 2),
                          CGPoint(x: display.maxX - 2, y: display.maxY - 2),
                          CGPoint(x: display.midX, y: display.midY)] {
                for size in AICursorSize.allCases {
                    let widths: [CGFloat?] = [nil, 80, 220, 400]
                    for width in widths {
                        let layout = AICursorPresentationLayout.make(at: point, display: display,
                                                                    scale: size.scale, captionWidth: width)
                        XCTAssertEqual(layout.frame.minX + layout.tip.x, point.x, accuracy: 0.0001)
                        XCTAssertEqual(layout.frame.minY + layout.tip.y, point.y, accuracy: 0.0001)
                        if let caption = layout.captionFrame {
                            let global = caption.offsetBy(dx: layout.frame.minX, dy: layout.frame.minY)
                            XCTAssertGreaterThanOrEqual(global.minX, display.minX + 8)
                            XCTAssertLessThanOrEqual(global.maxX, display.maxX - 8)
                            XCTAssertGreaterThanOrEqual(global.minY, display.minY + 8)
                            XCTAssertLessThanOrEqual(global.maxY, display.maxY - 8)
                            XCTAssertFalse(global.contains(point), "A caption must not cover its own target")
                        }
                    }
                }
            }
        }
    }

    func testCaptionInputIsOneBoundedHumanReadableLineWithoutControlCharacters() {
        XCTAssertEqual(AICursorCaptionPolicy.text("  Opening\n\tNotes\u{0000}  "), "Opening Notes")
        XCTAssertEqual(AICursorCaptionPolicy.text("\n\t\u{0000}"), "")
        let long = AICursorCaptionPolicy.text(String(repeating: "👩🏽‍💻 ", count: 500))
        XCTAssertLessThanOrEqual(long.count, 42)
        XCTAssertFalse(long.contains("\n"))
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertLessThanOrEqual(AICursorCaptionPolicy.duration(for: .speech), 3)
    }
}
