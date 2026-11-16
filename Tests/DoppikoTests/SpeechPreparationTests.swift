import Foundation
import XCTest
@testable import Doppiko

final class SpeechPreparationTests: XCTestCase {
    @MainActor
    func testPreparationIsSilentAndFreeThenSpeechClaimsSocketWithoutExtraRoundTrip() async throws {
        let suite = "SpeechPreparationTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let ready = expectation(description: "session created received")
        let socket = ScriptedSpeechSocket(onFirstReceive: { ready.fulfill() })
        var connections = 0
        let client = OpenAIClient(ledger: ledger, keyProvider: { "test-key" }, speechTransport: .realtime, speechSocketFactory: { _ in
            connections += 1
            return socket
        })

        client.prepareSpeech()
        client.prepareSpeech()
        await fulfillment(of: [ready], timeout: 1)
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(socket.sentCount, 0)
        XCTAssertEqual(ledger.estimatedSpent, 0)

        var streamed = Data()
        let wav = try await client.speech(text: "Done.", onPCM: { streamed.append($0) })
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(socket.sentCount, 1)
        XCTAssertEqual(socket.pingCount, 0, "A fresh session.created acknowledgement already proves liveness")
        XCTAssertEqual(streamed, Data([0, 0, 1, 0]))
        XCTAssertEqual(wav.count, 48)
        XCTAssertTrue(socket.isClosed)
        XCTAssertLessThan(ledger.estimatedSpent, OpenAIClient.speechReservation(for: "Done."))
    }

    @MainActor
    func testUnusedPreparationExpiresWithoutGeneratingOrReservingBudget() async throws {
        let suite = "SpeechExpiryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        let closed = expectation(description: "unused socket closed")
        let socket = ScriptedSpeechSocket(onClose: { closed.fulfill() })
        let client = OpenAIClient(ledger: ledger, keyProvider: { "test-key" }, speechTransport: .realtime, speechSocketFactory: { _ in socket },
                                  speechPreparationPolicy: .init(lifetime: 0.03))
        client.prepareSpeech()
        await fulfillment(of: [closed], timeout: 1)
        XCTAssertTrue(socket.isClosed)
        XCTAssertEqual(socket.sentCount, 0)
        XCTAssertEqual(ledger.estimatedSpent, 0)
    }

    @MainActor
    func testCancellingSpeechDuringPendingHandshakeRefundsWithoutGeneration() async throws {
        let suite = "SpeechHandshakeCancelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let started = expectation(description: "speech began")
        let socket = ScriptedSpeechSocket(holdFirstReceive: true)
        var keyReads = 0
        let client = OpenAIClient(ledger: ledger, keyProvider: {
            keyReads += 1
            if keyReads == 2 { started.fulfill() }
            return "test-key"
        }, speechTransport: .realtime, speechSocketFactory: { _ in socket })
        client.prepareSpeech()
        let speech = Task { try await client.speech(text: "Done.") }
        await fulfillment(of: [started], timeout: 1)
        XCTAssertEqual(ledger.estimatedSpent, OpenAIClient.speechReservation(for: "Done."), accuracy: 0.000001)
        speech.cancel()
        do {
            _ = try await speech.value
            XCTFail("Cancellation must end the pending speech call")
        } catch { }
        XCTAssertEqual(socket.sentCount, 0)
        XCTAssertTrue(socket.isClosed)
        XCTAssertEqual(ledger.estimatedSpent, 0)
    }

    @MainActor
    func testGenerationFailureNeverReplaysThePaidResponse() async throws {
        let suite = "SpeechNoReplayTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let socket = ScriptedSpeechSocket(packets: [
            .string("{\"type\":\"session.created\"}"),
            .string("{\"type\":\"error\"}")
        ])
        var connections = 0
        let client = OpenAIClient(ledger: ledger, keyProvider: { "test-key" }, speechTransport: .realtime, speechSocketFactory: { _ in
            connections += 1
            return socket
        })
        client.prepareSpeech()
        do {
            _ = try await client.speech(text: "Done.")
            XCTFail("The provider error must fail speech")
        } catch { }
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(socket.sentCount, 1)
        XCTAssertTrue(socket.isClosed)
        XCTAssertEqual(ledger.estimatedSpent, OpenAIClient.speechReservation(for: "Done."), accuracy: 0.000001)
    }

    @MainActor
    func testCancellationDropsUnusedSocketAndCachedSpeechDoesNotGenerateAgain() async throws {
        let suite = "SpeechCancelTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        var sockets: [ScriptedSpeechSocket] = []
        let client = OpenAIClient(ledger: ledger, keyProvider: { "test-key" }, speechTransport: .realtime, speechSocketFactory: { _ in
            let socket = ScriptedSpeechSocket()
            sockets.append(socket)
            return socket
        })
        client.prepareSpeech()
        client.cancelPreparedSpeech()
        XCTAssertTrue(try XCTUnwrap(sockets.first).isClosed)
        XCTAssertEqual(sockets.first?.sentCount, 0)
        let first = try await client.speech(text: "Done.")
        XCTAssertEqual(sockets.count, 2)
        let spent = ledger.estimatedSpent
        client.prepareSpeech()
        let last = try XCTUnwrap(sockets.last)
        XCTAssertFalse(last.isClosed)
        var pcm = Data()
        let cached = try await client.speech(text: "Done.", onPCM: { pcm.append($0) })
        XCTAssertEqual(cached, first)
        XCTAssertEqual(pcm, Data([0, 0, 1, 0]))
        XCTAssertEqual(last.sentCount, 0)
        XCTAssertTrue(last.isClosed)
        XCTAssertEqual(ledger.estimatedSpent, spent)
    }
}

private final class ScriptedSpeechSocket: SpeechSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var closed = false
    private var sent = 0
    private var pings = 0
    private var received = 0
    private let onFirstReceive: (() -> Void)?
    private let onClose: (() -> Void)?
    private let holdFirstReceive: Bool
    private var packets: [URLSessionWebSocketTask.Message] = [
        .string("{\"type\":\"session.created\"}"),
        .string("{\"type\":\"response.output_audio.delta\",\"delta\":\"AAABAA==\"}"),
        .string("{\"type\":\"response.done\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_token_details\":{\"text_tokens\":1},\"output_token_details\":{\"audio_tokens\":1}}}}")
    ]

    init(onFirstReceive: (() -> Void)? = nil, onClose: (() -> Void)? = nil,
         packets: [URLSessionWebSocketTask.Message]? = nil, holdFirstReceive: Bool = false) {
        self.onFirstReceive = onFirstReceive
        self.onClose = onClose
        self.holdFirstReceive = holdFirstReceive
        if let packets { self.packets = packets }
    }
    var isRunning: Bool { lock.withLock { running && !closed } }
    var isClosed: Bool { lock.withLock { closed } }
    var sentCount: Int { lock.withLock { sent } }
    var pingCount: Int { lock.withLock { pings } }
    func resume() { lock.withLock { running = true } }
    func close() {
        let notify = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        if notify { onClose?() }
    }
    private func nextPacket() throws -> (URLSessionWebSocketTask.Message, Bool) {
        try lock.withLock {
            guard running, !closed, !packets.isEmpty else { throw CancellationError() }
            received += 1
            return (packets.removeFirst(), received == 1)
        }
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        let (packet, first) = try nextPacket()
        if first { onFirstReceive?() }
        if first && holdFirstReceive { try await Task.sleep(nanoseconds: 30_000_000_000) }
        return packet
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try lock.withLock {
            guard running, !closed else { throw CancellationError() }
            sent += 1
        }
    }
    func ping() async throws {
        try lock.withLock {
            guard running, !closed else { throw CancellationError() }
            pings += 1
        }
    }
}
