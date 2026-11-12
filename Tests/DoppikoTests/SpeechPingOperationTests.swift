import Foundation
import XCTest
@testable import Doppiko

final class SpeechPingOperationTests: XCTestCase {
    @MainActor
    func testBackgroundDuplicateCallbacksFromMainActorCallerCompleteOnlyOnce() async throws {
        let operation = SpeechPingOperation()
        let drained = expectation(description: "all duplicate callbacks returned")
        try await operation.wait(start: { callback in
            DispatchQueue.global().async {
                callback(nil)
                callback(NSError(domain: NSPOSIXErrorDomain, code: 53))
                callback(nil)
                drained.fulfill()
            }
        })
        await fulfillment(of: [drained], timeout: 1)
    }

    func testFirstErrorWinsOverLaterSuccessOrError() async {
        let operation = SpeechPingOperation()
        let drained = expectation(description: "late callback returned")
        do {
            try await operation.wait(start: { callback in
                DispatchQueue.global().async {
                    callback(URLError(.networkConnectionLost))
                    callback(nil)
                    callback(URLError(.cancelled))
                    drained.fulfill()
                }
            })
            XCTFail("The first callback must determine the result")
        } catch {
            XCTAssertEqual((error as NSError).code, URLError.networkConnectionLost.rawValue)
        }
        await fulfillment(of: [drained], timeout: 1)
    }

    func testCloseBeforeContinuationInstallationIsLatchedWithoutStartingPing() async {
        let operation = SpeechPingOperation()
        operation.cancel()
        do {
            try await operation.wait(start: { _ in XCTFail("A closed operation must not start a transport ping") })
            XCTFail("Pre-install cancellation must finish the waiter")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testTaskCancellationCompletesWithoutTransportCallbackAndIgnoresLateCallbacks() async {
        let operation = SpeechPingOperation()
        let fixture = PingCallbackFixture()
        let started = expectation(description: "ping transport started")
        let cancelled = expectation(description: "transport cancellation requested")
        cancelled.assertForOverFulfill = true
        let finished = expectation(description: "waiter finished without a transport callback")
        let waiter = Task { () -> Bool in
            defer { fixture.markFinished(); finished.fulfill() }
            do {
                try await operation.wait(start: { callback in
                    fixture.store(callback)
                    started.fulfill()
                }, onCancel: { cancelled.fulfill() })
                return false
            } catch { return error is CancellationError }
        }
        await fulfillment(of: [started], timeout: 1)
        waiter.cancel()
        await fulfillment(of: [cancelled, finished], timeout: 1)
        guard fixture.isFinished else { XCTFail("Cancellation leaked the continuation"); return }
        let wasCancelled = await waiter.value
        XCTAssertTrue(wasCancelled)
        DispatchQueue.concurrentPerform(iterations: 20) { index in
            fixture.invoke(index.isMultiple(of: 2) ? nil : NSError(domain: NSPOSIXErrorDomain, code: 53))
        }
    }

    func testConcurrentSuccessErrorAndCancellationRacesNeverResumeTwiceOrHang() async {
        for _ in 0..<20 {
            let operation = SpeechPingOperation()
            let fixture = PingCallbackFixture()
            let started = expectation(description: "concurrent ping started")
            let finished = expectation(description: "concurrent waiter finished")
            let waiter = Task { () -> Result<Void, Error> in
                defer { fixture.markFinished(); finished.fulfill() }
                do {
                    try await operation.wait(start: { callback in fixture.store(callback); started.fulfill() })
                    return .success(())
                } catch { return .failure(error) }
            }
            await fulfillment(of: [started], timeout: 1)
            DispatchQueue.concurrentPerform(iterations: 60) { index in
                switch index % 3 {
                case 0: fixture.invoke(nil)
                case 1: fixture.invoke(NSError(domain: NSPOSIXErrorDomain, code: 53))
                default: operation.cancel(); waiter.cancel()
                }
            }
            await fulfillment(of: [finished], timeout: 1)
            guard fixture.isFinished else { XCTFail("Racing completion leaked the continuation"); return }
            if case .failure(let error) = await waiter.value {
                XCTAssertTrue(error is CancellationError || ((error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == 53))
            }
            fixture.invoke(nil)
            fixture.invoke(URLError(.cancelled))
        }
    }
}

/// Test transport state is locked because callbacks intentionally arrive from
/// concurrent background queues, matching CFNetwork's completion behavior.
private final class PingCallbackFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (Error?) -> Void)?
    private var finished = false
    func store(_ callback: @escaping @Sendable (Error?) -> Void) { lock.withLock { self.callback = callback } }
    func invoke(_ error: Error?) {
        let callback = lock.withLock { self.callback }
        callback?(error)
    }
    func markFinished() { lock.withLock { finished = true } }
    var isFinished: Bool { lock.withLock { finished } }
}
