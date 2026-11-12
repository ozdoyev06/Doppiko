import AppKit
import CoreGraphics
import Darwin
import XCTest
@testable import Doppiko

final class DesktopInputOriginTests: XCTestCase {
    @MainActor
    func testTaggedEscapeIsOwnEvenWhenSourcePIDIsUnavailable() throws {
        let cgEvent = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        cgEvent.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        DesktopInputOrigin.markKeyboardEvent(cgEvent)
        let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        XCTAssertTrue(DesktopInputOrigin.isOwnEvent(event))
    }

    @MainActor
    func testOwnProcessFallbackDoesNotNeedTag() throws {
        let cgEvent = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        cgEvent.setIntegerValueField(.eventSourceUserData, value: 0)
        cgEvent.setIntegerValueField(.eventSourceUnixProcessID, value: Int64(getpid()))
        let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        XCTAssertTrue(DesktopInputOrigin.isOwnEvent(event))
    }

    @MainActor
    func testUntaggedPhysicalEscapeIsNotOwn() throws {
        let cgEvent = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        cgEvent.setIntegerValueField(.eventSourceUserData, value: 0)
        cgEvent.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        XCTAssertFalse(DesktopInputOrigin.isOwnEvent(event))
    }
}
