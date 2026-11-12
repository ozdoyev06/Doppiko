import Foundation
import XCTest
@testable import Doppiko

final class FileAgentIntegrationTests: XCTestCase {
    @MainActor
    func testNativePrefetchMoveEvidenceAndUndoWorkWithoutScreensOrUserDirectories() async throws {
        let suite = "Doppiko.FileAgentIntegrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let manager = FileManager.default
        var roots: [FileAgentLocation: URL] = [:]
        for location in FileAgentLocation.allCases {
            let root = base.appendingPathComponent(location.rawValue, isDirectory: true)
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            roots[location] = root
        }
        let desktop = try XCTUnwrap(roots[.desktop])
        let names = (1...20).map { String(format: "item-%02d-retained-file-evidence.txt", $0) }
        var contents: [String: Data] = [:]
        for name in names {
            let data = Data(("Temporary fixture: " + name).utf8)
            contents[name] = data
            try data.write(to: desktop.appendingPathComponent(name))
        }
        let journal = base.appendingPathComponent("journal/moves.json")
        let allowedPrefix = base.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let service = FileAgentService(roots: roots, journalURL: journal, moveOperation: { source, destination in
            guard source.path.hasPrefix(allowedPrefix), destination.path.hasPrefix(allowedPrefix),
                  !destination.pathComponents.contains(where: { $0.lowercased() == ".trash" }) else {
                throw NSError(domain: "Doppiko.FileFixture", code: 1)
            }
            try FileManager.default.moveItem(at: source, to: destination)
        })
        let move: [String: Any] = ["action": "move", "location": "desktop", "paths": names,
            "destinationLocation": "desktop", "destinationFolder": "Archive", "createDestinationFolder": true]
        FileAgentFixtureProtocol.configure([
            try tool(move, id: "move_fixture"), answer("Moved all twenty files."),
            try tool(["action": "undo_move"], id: "undo_fixture"), answer("Restored all twenty files.")
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FileAgentFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        let ledger = BudgetLedger(defaults: defaults)
        ledger.beginTask()
        let client = OpenAIClient(ledger: ledger, rateLimitGate: APIRateLimitGate(defaults: defaults),
                                  keyProvider: { "file-integration-fixture" }, session: session)
        let metadataKeys = ["doppiko.lastResponseMetadata", "doppiko.lastTransportError", "doppiko.lastAPIError"]
        var saved: [String: Any] = [:]
        for key in metadataKeys { saved[key] = UserDefaults.standard.object(forKey: key) }
        var screenCaptures = 0
        let model = AppModel(persistenceEnabled: false, storageURL: base.appendingPathComponent("history.json"),
            userDefaults: defaults, networkEnabled: true, client: client, screenCapture: { _ in
                screenCaptures += 1
                throw DesktopError.captureFailed
            }, fileAgentService: service)
        model.soundEnabled = false
        model.screenEnabled = false
        model.computerEnabled = true
        model.decisionsEnabled = false
        model.webSearchEnabled = false
        defer {
            model.shutdown()
            session.invalidateAndCancel()
            FileAgentFixtureProtocol.configure([])
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: base)
            for key in metadataKeys {
                if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }

        model.send("Move all files from Desktop into folder Archive.", showConversation: false)
        await finish(model)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(FileAgentFixtureProtocol.requests.count, 2)
        let first = try XCTUnwrap(FileAgentFixtureProtocol.requests.first)
        let tools = first["tools"] as? [[String: Any]] ?? []
        XCTAssertTrue(tools.contains { $0["name"] as? String == "file_action" })
        let firstContext = inputStrings(first).joined(separator: "\n")
        XCTAssertTrue(firstContext.contains(try XCTUnwrap(names.last)), "Native listing must precede the first provider request")
        let second = try XCTUnwrap(FileAgentFixtureProtocol.requests.last)
        let fullReport = try XCTUnwrap(inputStrings(second).first { $0.contains("Native file-operation report") })
        XCTAssertGreaterThan(fullReport.count, 400)
        XCTAssertTrue(fullReport.contains(try XCTUnwrap(names.last)), "The final moved filename must survive the old400-character action-log boundary")
        let uuidPattern = "[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}"
        let transactionRange = try XCTUnwrap(fullReport.range(of: uuidPattern, options: .regularExpression))
        let transactionID = String(fullReport[transactionRange])
        XCTAssertTrue(model.sessions.flatMap { $0.memory.actions }.joined(separator: "\n").contains(transactionID))
        let archive = desktop.appendingPathComponent("Archive", isDirectory: true)
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: archive.path)), Set(names))
        for name in names {
            XCTAssertFalse(manager.fileExists(atPath: desktop.appendingPathComponent(name).path))
            XCTAssertEqual(try Data(contentsOf: archive.appendingPathComponent(name)), try XCTUnwrap(contents[name]))
        }
        XCTAssertFalse(manager.fileExists(atPath: base.appendingPathComponent(".Trash").path))
        XCTAssertTrue(manager.fileExists(atPath: journal.path))
        XCTAssertEqual(screenCaptures, 0)

        model.send("Undo the previous file move.", showConversation: false)
        await finish(model)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(FileAgentFixtureProtocol.requests.count, 4)
        XCTAssertEqual(model.messages.last?.text, "Restored all twenty files.")
        let undoRequest = try XCTUnwrap(FileAgentFixtureProtocol.requests.dropFirst(2).first)
        XCTAssertTrue(inputStrings(undoRequest).joined(separator: "\n").contains(transactionID), "The next task must retain the exact move transaction")
        for name in names {
            XCTAssertEqual(try Data(contentsOf: desktop.appendingPathComponent(name)), try XCTUnwrap(contents[name]))
            XCTAssertFalse(manager.fileExists(atPath: archive.appendingPathComponent(name).path))
        }
        XCTAssertEqual(screenCaptures, 0)
        XCTAssertFalse(manager.fileExists(atPath: base.appendingPathComponent(".Trash").path))
    }

    @MainActor private func finish(_ model: AppModel) async {
        let deadline = Date().addingTimeInterval(4)
        while model.isBusy, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isBusy, "Local file and intercepted response fixtures should finish without external services")
    }
    private func inputStrings(_ payload: [String: Any]) -> [String] {
        func strings(_ value: Any) -> [String] {
            if let value = value as? String { return [value] }
            if let value = value as? [Any] { return value.flatMap(strings) }
            if let value = value as? [String: Any] { return value.values.flatMap(strings) }
            return []
        }
        return strings(payload["input"] ?? [])
    }
    private func answer(_ text: String) -> [String: Any] {
        ["id": "file_answer_fixture", "status": "completed", "usage": ["input_tokens": 100, "output_tokens": 10],
         "output": [["type": "message", "status": "completed", "content": [["type": "output_text", "text": text]]]]]
    }
    private func tool(_ arguments: [String: Any], id: String) throws -> [String: Any] {
        ["id": id, "status": "completed", "usage": ["input_tokens": 100, "output_tokens": 10],
         "output": [["type": "function_call", "name": "file_action", "call_id": id,
                     "arguments": String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)]]]
    }
}

private final class FileAgentFixtureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var replies: [[String: Any]] = []
    private static var payloads: [[String: Any]] = []
    static var requests: [[String: Any]] { lock.withLock { payloads } }
    static func configure(_ values: [[String: Any]]) { lock.withLock { replies = values; payloads = [] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { }
    override func startLoading() {
        let body = request.httpBody ?? readBody()
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let reply = Self.lock.withLock { () -> [String: Any]? in
            Self.payloads.append(payload)
            return Self.replies.isEmpty ? nil : Self.replies.removeFirst()
        }
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONSerialization.data(withJSONObject: reply) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    private func readBody() -> Data {
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        return data
    }
}
