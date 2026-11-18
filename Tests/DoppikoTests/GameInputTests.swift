import Foundation
import XCTest
@testable import Doppiko

@MainActor
final class GameInputTests: XCTestCase {
    func testRealPointerMovesDuringHeldKeysAndStopsAtTheTarget() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let command = try GameInputRequest(arguments: ["targetBundleID": "test.game", "action": "perform",
            "pointer": ["x": 80, "y": 40], "roles": [["role": "speed", "keys": ["W"], "durationSeconds": 1]]])
        let snapshot = DesktopSnapshot(jpegData: Data(), width: 100, height: 100,
            displayBounds: CGRect(x: 10, y: 20, width: 100, height: 100), displayID: 1, cursor: .zero, trail: [], capturedAt: Date())
        let task = Task { try await fixture.controller.perform(command, snapshot: snapshot) }
        await eventually { fixture.fake.held == [.w] }
        fixture.advance(0.1)
        XCTAssertGreaterThan(fixture.fake.pointerPoints.first?.x ?? 0, 0)
        XCTAssertLessThan(fixture.fake.pointerPoints.first?.x ?? 90, 90)
        fixture.advance(0.15)
        XCTAssertEqual(fixture.fake.pointerPoints.last, CGPoint(x: 90, y: 60))
        XCTAssertEqual(fixture.fake.held, [.w])
        fixture.advance(1)
        let result = try await task.value
        XCTAssertTrue(result.contains("\"pointerReached\":true"))
        XCTAssertEqual(fixture.fake.pointerPoints.count, 2)
        XCTAssertTrue(fixture.fake.held.isEmpty)
    }

    func testSteeringExpiryDoesNotReleaseTheSpeedRole() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([
            .init(role: .speed, keys: ["W"], durationSeconds: 2.8),
            .init(role: .steering, keys: ["D"], durationSeconds: 0.8)
        ])
        await eventually { fixture.fake.held == [.w, .d] }
        fixture.advance(1)
        await eventually { fixture.fake.held == [.w] }
        XCTAssertEqual(fixture.fake.ups(for: .d), 1)
        XCTAssertEqual(fixture.fake.ups(for: .w), 0)
        fixture.advance(2)
        await eventually { fixture.fake.held.isEmpty }
        let result = try await task.value
        let report = try JSONDecoder().decode(GameInputExecutionReport.self, from: Data(result.utf8))
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
        XCTAssertEqual(report.scope, "input_lease")
        XCTAssertEqual(report.keyDownCount, 2)
        XCTAssertEqual(report.controlledSeconds, 2.8, accuracy: 0.001,
                       "Concurrent roles count once and late polling cannot extend the authorized lease")
    }

    func testDelayedDeadlinePollCannotManufactureLongTaskControlTime() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([.init(role: .speed, keys: ["W"], durationSeconds: 1)])
        await eventually { fixture.fake.held == [.w] }
        fixture.advance(20)
        let result = try await task.value
        let report = try JSONDecoder().decode(GameInputExecutionReport.self, from: Data(result.utf8))
        XCTAssertEqual(report.controlledSeconds, 1, accuracy: 0.001)
        XCTAssertTrue(fixture.fake.held.isEmpty)
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
    }

    func testDelayedBrakePollDoesNotCountThrottleBeforeItWasDelivered() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([
            .init(role: .speed, keys: ["W"], durationSeconds: 2.8),
            .init(role: .auxiliary, keys: ["S"], durationSeconds: 0.8)
        ])
        await eventually { fixture.fake.held == [.s] }
        fixture.advance(1)
        await eventually { fixture.fake.held == [.w] }
        fixture.advance(2)
        let result = try await task.value
        let report = try JSONDecoder().decode(GameInputExecutionReport.self, from: Data(result.utf8))
        XCTAssertEqual(report.controlledSeconds, 2.6, accuracy: 0.001,
                       "Count the 0.8s brake lease plus 1.8s of subsequently delivered throttle")
        XCTAssertFalse(fixture.fake.everHeldTogether(.w, .s))
    }

    func testSharedKeyRemainsDownUntilItsLastRoleExpires() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([
            .init(role: .speed, keys: ["W"], durationSeconds: 2.8),
            .init(role: .auxiliary, keys: ["W"], durationSeconds: 1)
        ])
        await eventually { fixture.fake.held == [.w] }
        XCTAssertEqual(fixture.fake.downs(for: .w), 1)
        fixture.advance(2)
        XCTAssertEqual(fixture.fake.held, [.w])
        XCTAssertEqual(fixture.fake.ups(for: .w), 0)
        fixture.advance(2)
        await eventually { fixture.fake.held.isEmpty }
        _ = try await task.value
        XCTAssertEqual(fixture.fake.downs(for: .w), 1)
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
    }

    func testBrakeTakesPriorityAndGasReturnsAfterBrakeExpiry() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([
            .init(role: .speed, keys: ["W"], durationSeconds: 2.8),
            .init(role: .auxiliary, keys: ["S"], durationSeconds: 0.8)
        ])
        await eventually { fixture.fake.held == [.s] }
        XCTAssertFalse(fixture.fake.everHeldTogether(.w, .s))
        fixture.advance(1)
        await eventually { fixture.fake.held == [.w] }
        XCTAssertEqual(fixture.fake.ups(for: .s), 1)
        XCTAssertFalse(fixture.fake.everHeldTogether(.w, .s))
        fixture.advance(2)
        await eventually { fixture.fake.held.isEmpty }
        _ = try await task.value
    }

    func testOpposingSteeringKeysAreNeutral() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([
            .init(role: .steering, keys: ["A", "D"], durationSeconds: 1),
            .init(role: .speed, keys: ["W"], durationSeconds: 0.8)
        ])
        await eventually { fixture.fake.held == [.w] }
        XCTAssertEqual(fixture.fake.downs(for: .a), 0)
        XCTAssertEqual(fixture.fake.downs(for: .d), 0)
        fixture.advance(2)
        await eventually { fixture.fake.held.isEmpty }
        _ = try await task.value
        XCTAssertEqual(fixture.fake.events.filter { $0.key == .a || $0.key == .d }, [])
    }

    func testFullyNeutralPlanReportsNoNativeControlProgress() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([.init(role: .steering, keys: ["A", "D"], durationSeconds: 1)])
        await eventually { fixture.controller.statusString.contains("running") }
        fixture.advance(1)
        let result = try await task.value
        let report = try JSONDecoder().decode(GameInputExecutionReport.self, from: Data(result.utf8))
        XCTAssertTrue(fixture.fake.events.isEmpty)
        XCTAssertEqual(report.keyDownCount, 0)
        XCTAssertEqual(report.controlledSeconds, 0)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
        XCTAssertEqual(object["taskComplete"] as? Bool, false)
        XCTAssertEqual(object["requiresObservation"] as? Bool, true)
    }

    func testFocusLossLockEscapeAndTargetExitReleaseOnlyOwnedKeys() async {
        for interruption in GameInputFake.Interruption.allCases {
            let fixture = GameInputFixture()
            defer { fixture.stop() }
            _ = fixture.start([
                .init(role: .speed, keys: ["W"], durationSeconds: 2.8),
                .init(role: .steering, keys: ["D"], durationSeconds: 2.8)
            ])
            await eventually { fixture.fake.held == [.w, .d] }
            fixture.fake.interrupt(interruption)
            fixture.controller.pollForTesting()
            await eventually { fixture.fake.held.isEmpty }
            let released = fixture.fake.events.filter { !$0.down }.map(\.key)
            XCTAssertEqual(Set(released), [.w, .d], "Interruption: \(interruption)")
            XCTAssertEqual(released.count, 2, "Interruption: \(interruption)")
            XCTAssertEqual(fixture.fake.ups(for: .h), 0)
        }
    }

    func testInitialPhysicalKeyHoldRejectsThePlanBeforeAnyDownEvent() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        fixture.fake.setPhysicalKeys([.w])
        await expectRejected(fixture, roles: [.init(role: .speed, keys: ["W"], durationSeconds: 1)])
        XCTAssertTrue(fixture.fake.events.isEmpty)
    }

    func testFocusLossReleasesKeysAndReturnsTheExactPausedTarget() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([.init(role: .speed, keys: ["W"], durationSeconds: 2.8)])
        await eventually { fixture.fake.held == [.w] }
        fixture.fake.setFocus(43)
        fixture.controller.pollForTesting()
        do {
            _ = try await task.value
            XCTFail("Focus loss must pause the lease")
        } catch GameInputError.focusLost(let targetPID) {
            XCTAssertEqual(targetPID, 42)
        } catch { XCTFail("Expected typed focus loss, got \(error)") }
        XCTAssertTrue(fixture.fake.held.isEmpty)
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
    }

    func testBackgroundTargetIsTypedFocusLossBeforeAnyInput() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        fixture.fake.setFocus(43)
        do {
            _ = try await fixture.controller.perform(.init(targetBundleID: "test.game", roles: [
                .init(role: .speed, keys: ["W"], durationSeconds: 1)
            ]), targetPID: 42)
            XCTFail("A background game must pause before input")
        } catch GameInputError.focusLost(let targetPID) {
            XCTAssertEqual(targetPID, 42)
        } catch { XCTFail("Expected typed focus loss, got \(error)") }
        XCTAssertTrue(fixture.fake.events.isEmpty)
    }

    func testFocusWaitSendsNoInputAndReturnsOnlyForTheOriginalGame() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        fixture.fake.setFocus(43)
        let waiting = Task { try await fixture.controller.waitForFocus(targetBundleID: "test.game", targetPID: 42) }
        defer { waiting.cancel() }
        await eventually { fixture.controller.statusString.contains("waiting_for_focus") }
        try await Task.sleep(for: .milliseconds(280))
        XCTAssertTrue(fixture.controller.statusString.contains("waiting_for_focus"))
        XCTAssertTrue(fixture.fake.events.isEmpty)
        fixture.fake.setFocus(42)
        try await waiting.value
        XCTAssertFalse(fixture.controller.statusString.contains("waiting_for_focus"))
        XCTAssertTrue(fixture.fake.events.isEmpty, "Focus returning must not replay the expired lease")
    }

    func testFocusWaitCancellationAndStandaloneStopCannotResume() async {
        for stopController in [false, true] {
            let fixture = GameInputFixture()
            defer { fixture.stop() }
            fixture.fake.setFocus(43)
            let waiting = Task { try await fixture.controller.waitForFocus(targetBundleID: "test.game", targetPID: 42) }
            await eventually { fixture.controller.statusString.contains("waiting_for_focus") }
            if stopController { fixture.controller.stop() } else { waiting.cancel() }
            fixture.fake.setFocus(42)
            do {
                try await waiting.value
                XCTFail("A cancelled focus wait must never resume")
            } catch is CancellationError { }
            catch { XCTFail("Expected cancellation, got \(error)") }
            XCTAssertTrue(fixture.fake.events.isEmpty)
        }
    }

    func testFocusWaitRejectsTargetExitLockAndEscape() async {
        for interruption in [GameInputFake.Interruption.targetExit, .screenLock, .escape] {
            let fixture = GameInputFixture()
            defer { fixture.stop() }
            fixture.fake.setFocus(43)
            let waiting = Task { try await fixture.controller.waitForFocus(targetBundleID: "test.game", targetPID: 42) }
            await eventually { fixture.controller.statusString.contains("waiting_for_focus") }
            fixture.fake.interrupt(interruption)
            fixture.fake.setFocus(42)
            await expectHardInterruption(waiting)
            XCTAssertTrue(fixture.fake.events.isEmpty)
        }
    }

    func testPausedUserInputWaitsForAQuietGameReturn() async throws {
        for mouseTakeover in [false, true] {
            let fixture = GameInputFixture()
            defer { fixture.stop() }
            fixture.fake.setFocus(43)
            if mouseTakeover { fixture.fake.setOtherPhysicalInput(true) }
            else { fixture.fake.setPhysicalKeys([.h]) }
            let waiting = Task { try await fixture.controller.waitForFocus(targetBundleID: "test.game", targetPID: 42) }
            defer { waiting.cancel() }
            await eventually { fixture.controller.statusString.contains("waiting_for_focus") }
            try await Task.sleep(for: .milliseconds(280))
            XCTAssertTrue(fixture.controller.statusString.contains("waiting_for_focus"), "Using another app must leave the game task paused")
            fixture.fake.setFocus(42)
            try await Task.sleep(for: .milliseconds(280))
            XCTAssertTrue(fixture.controller.statusString.contains("waiting_for_focus"), "The click or key that returns to the game must finish first")
            fixture.fake.setOtherPhysicalInput(false)
            fixture.fake.setPhysicalKeys([])
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(fixture.controller.statusString.contains("waiting_for_focus"), "Returning requires a quiet interval, not one clean sample")
            try await waiting.value
            XCTAssertTrue(fixture.fake.events.isEmpty)
        }
    }

    func testPhysicalTakeoverWinsOverSimultaneousFocusLoss() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([.init(role: .speed, keys: ["W"], durationSeconds: 2.8)])
        await eventually { fixture.fake.held == [.w] }
        fixture.fake.setFocus(43)
        fixture.fake.setPhysicalKeys([.h])
        fixture.controller.pollForTesting()
        do {
            _ = try await task.value
            XCTFail("Physical takeover must stop control")
        } catch GameInputError.interrupted { }
        catch { XCTFail("Physical takeover must not become a resumable focus pause: \(error)") }
        XCTAssertTrue(fixture.fake.held.isEmpty)
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
        XCTAssertEqual(fixture.fake.ups(for: .h), 0)
    }

    private func expectHardInterruption(_ waiting: Task<Void, Error>,
                                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await waiting.value
            XCTFail("Paused control must not resume after a hard interruption", file: file, line: line)
        } catch GameInputError.interrupted { }
        catch { XCTFail("Expected a hard interruption, got \(error)", file: file, line: line) }
    }

    func testTaskCancellationReleasesKeysWithoutWaitingForTheirDeadline() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([.init(role: .speed, keys: ["W"], durationSeconds: 2.8)])
        await eventually { fixture.fake.held == [.w] }
        task.cancel()
        await eventually { fixture.fake.held.isEmpty }
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
        XCTAssertEqual(fixture.fake.now, 100)
    }

    func testStopIsIdempotentAndReleasesEachOwnedKeyOnce() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        _ = fixture.start([
            .init(role: .speed, keys: ["W"], durationSeconds: 2.8),
            .init(role: .steering, keys: ["D"], durationSeconds: 2.8)
        ])
        await eventually { fixture.fake.held == [.w, .d] }
        fixture.controller.stop()
        fixture.controller.stop()
        await eventually { fixture.fake.held.isEmpty }
        fixture.controller.pollForTesting()
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
        XCTAssertEqual(fixture.fake.ups(for: .d), 1)
        XCTAssertEqual(fixture.fake.events.filter { !$0.down }.count, 2)
    }

    func testDeadlineReleasesOnBackgroundQueueWhileTheUIActorIsBlocked() async throws {
        let fixture = GameInputFixture(automaticallySchedules: true)
        defer { fixture.stop() }
        let task = fixture.start([.init(role: .speed, keys: ["W"], durationSeconds: 0.2)])
        await eventually { fixture.fake.held == [.w] }
        fixture.fake.advance(1) // Deliberately do NOT poll from MainActor.
        let released = DispatchSemaphore(value: 0)
        let fake = fixture.fake
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(80)) {
            if fake.held.isEmpty { released.signal() }
        }
        XCTAssertEqual(released.wait(timeout: .now() + .milliseconds(300)), .success,
                       "The independent deadline must not depend on the blocked UI actor")
        _ = try await task.value
        XCTAssertEqual(fixture.fake.ups(for: .w), 1)
    }

    func testCommandOptionControlAndUnknownKeysRejectTheWholePlan() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        for key in ["CMD", "COMMAND", "OPTION", "ALT", "CONTROL", "CTRL", "CMD+W", "not-a-key"] {
            await expectRejected(fixture, roles: [
                .init(role: .speed, keys: ["W"], durationSeconds: 1),
                .init(role: .auxiliary, keys: [key], durationSeconds: 1)
            ])
            XCTAssertTrue(fixture.fake.events.isEmpty, "Rejected key: \(key)")
        }
    }

    func testNonDrivingGameAcceptsCustomChordAndMenuReturn() async throws {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        let task = fixture.start([.init(role: .auxiliary, keys: ["W","S","J","K","RETURN"], durationSeconds: 0.5)], bundle: "test.game")
        await eventually { fixture.fake.held == [.w,.s,.j,.k,.enter] }
        fixture.advance(0.6)
        _ = try await task.value
        XCTAssertTrue(fixture.fake.held.isEmpty)
        XCTAssertEqual(Set(GameInputKey.allCases.map(\.code)).count, GameInputKey.allCases.count)
    }

    func testInvalidDurationsRejectTheWholePlanBeforeEvents() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        for duration in [0, 0.01, -1, 3.01, 100, Double.nan, Double.infinity, -Double.infinity] {
            await expectRejected(fixture, roles: [
                .init(role: .speed, keys: ["W"], durationSeconds: 1),
                .init(role: .steering, keys: ["D"], durationSeconds: duration)
            ])
            XCTAssertTrue(fixture.fake.events.isEmpty)
        }
    }

    func testDuplicateRolesRejectTheWholePlanBeforeEvents() async {
        let fixture = GameInputFixture()
        defer { fixture.stop() }
        await expectRejected(fixture, roles: [
            .init(role: .speed, keys: ["W"], durationSeconds: 1),
            .init(role: .speed, keys: ["S"], durationSeconds: 1)
        ])
        XCTAssertTrue(fixture.fake.events.isEmpty)
    }

    private func expectRejected(_ fixture: GameInputFixture, roles: [GameInputRoleCommand],
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await fixture.controller.perform(GameInputRequest(targetBundleID: "test.game", roles: roles))
            XCTFail("Invalid plan must throw before input", file: file, line: line)
        } catch { }
    }

    private func eventually(file: StaticString = #filePath, line: UInt = #line,
                            _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(1)
        while !condition(), Date() < deadline {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for fake input state", file: file, line: line)
    }
}

@MainActor
private final class GameInputFixture {
    let fake: GameInputFake
    let controller: GameInputController
    private var tasks: [Task<String, Error>] = []

    init(automaticallySchedules: Bool = false) {
        let state = GameInputFake()
        fake = state
        controller = GameInputController(
            io: GameInputIO(send: { key, down in state.send(key, down) },
                            pointerLocation: { .zero }, move: { point, _ in state.recordPointer(point); return true },
                            environment: { _ in state.environment() }),
            resolveTarget: { bundleID, _ in ["test.game", "app.zanderrroff.motorcoast.mac"].contains(bundleID) ? 42 : nil },
            clock: { state.now }, automaticallySchedules: automaticallySchedules)
    }

    func start(_ roles: [GameInputRoleCommand], bundle: String = "app.zanderrroff.motorcoast.mac") -> Task<String, Error> {
        let controller = controller
        let request = GameInputRequest(targetBundleID: bundle, roles: roles)
        let task = Task { try await controller.perform(request) }
        tasks.append(task)
        return task
    }

    func advance(_ seconds: TimeInterval) {
        fake.advance(seconds)
        controller.pollForTesting()
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        controller.stop()
    }
}

private final class GameInputFake: @unchecked Sendable {
    struct Event: Equatable {
        let key: GameInputKey
        let down: Bool
    }
    enum Interruption: CaseIterable { case focusLoss, screenLock, escape, targetExit }
    private let lock = NSLock()
    private var recorded: [Event] = []
    private var heldHistory: [Set<GameInputKey>] = []
    private var positions: [CGPoint] = []
    var pointerPoints: [CGPoint] { lock.withLock { positions } }
    func recordPointer(_ point: CGPoint) { lock.withLock { positions.append(point) } }
    private var owned: Set<GameInputKey> = []
    private var time: TimeInterval = 100
    private var frontmost: pid_t? = 42
    private var locked = false
    private var emergency = false
    private var alive = true
    private var physical: Set<GameInputKey> = []
    private var otherPhysical = false

    var events: [Event] { lock.lock(); defer { lock.unlock() }; return recorded }
    var held: Set<GameInputKey> { lock.lock(); defer { lock.unlock() }; return owned }
    var now: TimeInterval { lock.lock(); defer { lock.unlock() }; return time }

    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; time += seconds }
    func setPhysicalKeys(_ keys: Set<GameInputKey>) { lock.lock(); defer { lock.unlock() }; physical = keys }
    func setFocus(_ pid: pid_t?) { lock.lock(); defer { lock.unlock() }; frontmost = pid }
    func setOtherPhysicalInput(_ held: Bool) { lock.lock(); defer { lock.unlock() }; otherPhysical = held }
    func send(_ key: GameInputKey, _ down: Bool) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(Event(key: key, down: down))
        if down { owned.insert(key) } else { owned.remove(key) }
        heldHistory.append(owned)
    }
    func environment() -> GameInputEnvironment {
        lock.lock(); defer { lock.unlock() }
        return GameInputEnvironment(frontmostPID: frontmost, screenLocked: locked,
                                    emergencyStop: emergency, physicalHeldKeys: physical, targetAlive: alive,
                                    otherPhysicalKeysHeld: otherPhysical)
    }
    func interrupt(_ reason: Interruption) {
        lock.lock(); defer { lock.unlock() }
        // A physical key outside the plan must never receive an artificial key-up.
        physical = [.h]
        switch reason {
        case .focusLoss: frontmost = 43
        case .screenLock: locked = true
        case .escape: emergency = true
        case .targetExit: alive = false
        }
    }
    func downs(for key: GameInputKey) -> Int { events.filter { $0.key == key && $0.down }.count }
    func ups(for key: GameInputKey) -> Int { events.filter { $0.key == key && !$0.down }.count }
    func everHeldTogether(_ first: GameInputKey, _ second: GameInputKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return heldHistory.contains { $0.contains(first) && $0.contains(second) }
    }
}
