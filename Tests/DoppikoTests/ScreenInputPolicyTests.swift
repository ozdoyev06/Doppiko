import XCTest
@testable import Doppiko

final class ScreenInputPolicyTests: XCTestCase {
    func testVoiceKeepsContextForShortQuestionsStationaryPointingAndGreetings() {
        // These inputs intentionally have neither a screen keyword nor a
        // completed loop. The hold-to-talk origin supplies the visual intent.
        for phrase in ["А это?", "Что тут?", "Can you read this?", "Привет"] {
            XCTAssertTrue(ScreenInputPolicy.needsScreen(
                origin: .voice, screenEnabled: true, createsDrawing: false,
                drawingReferencesScreen: false, explicitlyNeedsScreen: false,
                hasMeaningfulGesture: false), phrase)
        }
    }

    func testTypedChatOnlyUsesScreenWhenRequestedOrPointedTo() {
        for explicit in [false, true] {
            for gesture in [false, true] {
                XCTAssertEqual(ScreenInputPolicy.needsScreen(
                    origin: .typed, screenEnabled: true, createsDrawing: false,
                    drawingReferencesScreen: false, explicitlyNeedsScreen: explicit,
                    hasMeaningfulGesture: gesture), explicit || gesture)
            }
        }
    }

    func testOriginalArtworkOmitsScreenUnlessItUsesAVisibleReference() {
        for origin in [ScreenInputPolicy.Origin.typed, .voice] {
            for explicit in [false, true] {
                for gesture in [false, true] {
                    for reference in [false, true] {
                        XCTAssertEqual(ScreenInputPolicy.needsScreen(
                            origin: origin, screenEnabled: true, createsDrawing: true,
                            drawingReferencesScreen: reference, explicitlyNeedsScreen: explicit,
                            hasMeaningfulGesture: gesture), reference)
                    }
                }
            }
        }
    }

    func testDisabledScreenAlwaysExcludesVisualContext() {
        for origin in [ScreenInputPolicy.Origin.typed, .voice] {
            for createsDrawing in [false, true] {
                for reference in [false, true] {
                    for explicit in [false, true] {
                        for gesture in [false, true] {
                            XCTAssertFalse(ScreenInputPolicy.needsScreen(
                                origin: origin, screenEnabled: false, createsDrawing: createsDrawing,
                                drawingReferencesScreen: reference, explicitlyNeedsScreen: explicit,
                                hasMeaningfulGesture: gesture))
                        }
                    }
                }
            }
        }
    }
}
