import Foundation
import XCTest
@testable import Doppiko

final class BrowserAgentTests: XCTestCase {
    @MainActor
    func testUnsafeURLsAndExecutableArgumentsAreRejectedBeforeAnyBackendOperation() async throws {
        let backend = BrowserBackendFixture()
        let agent = BrowserAgent(backend: backend)
        for url in ["file:///etc/passwd", "data:text/html,hello", "javascript:alert(1)", "ftp://example.com/a",
                    "https://user:password@example.com/", "https://user@example.com/", "http://localhost/",
                    "http://localhost./", "https://device.local/", "http://127.0.0.1/", "http://127.1/",
                    "http://2130706433/", "http://0x7f000001/", "http://0177.0.0.1/", "http://10.2.3.4/",
                    "http://172.16.1.2/", "http://192.168.1.1/", "http://169.254.169.254/", "http://100.64.0.1/",
                    "http://[::1]/", "http://[fc00::1]/", "http://[fe80::1]/", "http://[::ffff:127.0.0.1]/"] {
            do { _ = try await agent.execute(["action": "open", "url": url]); XCTFail("Unsafe address was accepted: \(url)") }
            catch BrowserAgentError.unsafeURL { }
        }
        let invalidArguments: [[String: Any]] = [
            ["action": "read", "javascript": "document.forms[0].submit()"],
            ["action": "open", "url": "https://example.com", "script": "buy()"],
            ["action": "submit", "url": "https://example.com"],
            ["action": "follow", "index": true], ["action": "follow", "index": 1]
        ]
        for arguments in invalidArguments {
            do { _ = try await agent.execute(arguments); XCTFail("Unsupported tool arguments were accepted") }
            catch BrowserAgentError.invalidArguments { }
        }
        XCTAssertTrue(backend.opened.isEmpty)
        XCTAssertEqual(backend.readCount, 0)
    }

    @MainActor
    func testReportsBoundDOMAndActualLinksAsUntrustedData() async throws {
        let backend = BrowserBackendFixture()
        backend.page = BrowserAgentPage(url: "https://example.com/quotes", title: String(repeating: "T", count: 300),
            text: String(repeating: "Я", count: 20_000), links: [
                .init(text: "Private", url: "http://127.0.0.1/"), .init(text: "Execute", url: "javascript:buy()")
            ] + (0..<40).map {
                .init(text: String(repeating: "L", count: 200), url: "https://example.com/item/\($0)")
            })
        let agent = BrowserAgent(backend: backend)
        let raw = try await agent.execute(["action": "open", "url": backend.page.url])
        let report = try json(raw)
        XCTAssertEqual(report["status"] as? String, "ready")
        XCTAssertEqual(report["contentIsUntrusted"] as? Bool, true)
        let observedAt = try XCTUnwrap(report["observedAt"] as? String)
        XCTAssertNotNil(ISO8601DateFormatter().date(from: observedAt))
        XCTAssertEqual(report["partial"] as? Bool, false)
        XCTAssertEqual(report["truncated"] as? Bool, true)
        XCTAssertEqual((report["title"] as? String)?.count, 240)
        XCTAssertEqual((report["text"] as? String)?.count, 12_000)
        let links = try XCTUnwrap(report["links"] as? [[String: Any]])
        XCTAssertEqual(links.count, 30)
        XCTAssertEqual(links.first?["index"] as? Int, 1)
        XCTAssertEqual(links.last?["index"] as? Int, 30)
        XCTAssertEqual((links.first?["text"] as? String)?.count, 120)
        XCTAssertLessThanOrEqual(raw.utf8.count, 64_000)
        XCTAssertFalse(raw.contains("127.0.0.1"))
        XCTAssertFalse(raw.contains("javascript:"))
        backend.page.text = String(repeating: "👋", count: 12_000)
        backend.page.links = (0..<30).map { .init(text: "Article", url: "https://example.com/\($0)?q=" + String(repeating: "a", count: 1900)) }
        let large = try await agent.execute(["action": "links"])
        XCTAssertLessThanOrEqual(large.utf8.count, 64_000)
        XCTAssertLessThan((try json(large)["links"] as? [[String: Any]])?.count ?? 30, 30)
    }

    @MainActor
    func testFollowUsesThePreviouslyExtractedURLRatherThanARenumberedOrInventedTarget() async throws {
        let backend = BrowserBackendFixture()
        let first = BrowserAgentLink(text: "First", url: "https://example.com/first")
        let second = BrowserAgentLink(text: "Second", url: "https://example.com/second")
        backend.page = BrowserAgentPage(url: "https://example.com/", text: "Public source", links: [first, second])
        let agent = BrowserAgent(backend: backend)
        _ = try await agent.execute(["action": "open", "url": backend.page.url])
        backend.page.links = [second, first]
        _ = try await agent.execute(["action": "follow", "index": 1])
        XCTAssertEqual(backend.opened.map(\.absoluteString), ["https://example.com/", first.url])
        XCTAssertEqual(backend.readCount, 1)
        do { _ = try await agent.execute(["action": "follow", "index": 31]); XCTFail("An unobserved index must not navigate") }
        catch BrowserAgentError.invalidArguments { }
        XCTAssertEqual(backend.opened.count, 2)
    }

    @MainActor
    func testChangedPageRejectsAStaleLinkWithoutNavigating() async throws {
        let backend = BrowserBackendFixture()
        backend.page = BrowserAgentPage(url: "https://example.com/", text: "Public source",
            links: [.init(text: "Article", url: "https://example.com/article")])
        let agent = BrowserAgent(backend: backend)
        _ = try await agent.execute(["action": "open", "url": backend.page.url])
        backend.page.url = "https://example.com/other"
        let result = try json(await agent.execute(["action": "follow", "index": 1]))
        XCTAssertEqual(result["status"] as? String, "stale_observation")
        XCTAssertEqual(result["partial"] as? Bool, true)
        XCTAssertEqual(backend.opened.count, 1)
    }

    @MainActor
    func testPublicSignInHeaderRemainsReadableButRealWallsAreExplicitAndNotFollowable() async throws {
        let backend = BrowserBackendFixture()
        backend.page = BrowserAgentPage(url: "https://example.com/quotes", title: "Trading quotes",
            text: "Sign in · BTC/USD 96,000 · " + String(repeating: "Public market information. ", count: 200))
        let agent = BrowserAgent(backend: backend)
        let publicPage = try json(await agent.execute(["action": "open", "url": backend.page.url]))
        XCTAssertEqual(publicPage["status"] as? String, "ready")
        backend.page.hasLoginForm = true
        let login = try json(await agent.execute(["action": "read"]))
        XCTAssertEqual(login["status"] as? String, "login_required")
        backend.page.hasLoginForm = false
        let publicText = backend.page.text
        backend.page.text = "Please sign in to continue."
        let mandatory = try json(await agent.execute(["action": "read"]))
        XCTAssertEqual(mandatory["status"] as? String, "login_required")
        backend.page.text = publicText
        for status in ["blocked", "login_required", "access_denied", "timeout", "unavailable"] {
            backend.page.status = status
            backend.page.links = [.init(text: "Order", url: "https://example.com/order")]
            let report = try json(await agent.execute(["action": "open", "url": backend.page.url]))
            XCTAssertEqual(report["status"] as? String, status)
            XCTAssertEqual(report["partial"] as? Bool, true)
            do { _ = try await agent.execute(["action": "follow", "index": 1]); XCTFail("A blocked report cannot authorize follow-up navigation") }
            catch BrowserAgentError.invalidArguments { }
        }
    }

    @MainActor
    func testUnsafeRedirectReportCannotPublishPrivatePageContent() async throws {
        let backend = BrowserBackendFixture()
        backend.navigatedURL = "http://127.0.0.1/"
        backend.page.text = "PRIVATE_LOCAL_PAGE_CONTENT"
        let agent = BrowserAgent(backend: backend)
        let raw = try await agent.execute(["action": "open", "url": "https://example.com/"])
        let report = try json(raw)
        XCTAssertEqual(report["status"] as? String, "blocked")
        XCTAssertEqual(report["url"] as? String, "")
        XCTAssertEqual(report["text"] as? String, "")
        XCTAssertFalse(raw.contains("PRIVATE_LOCAL_PAGE_CONTENT"))
        XCTAssertEqual(backend.opened.count, 1)
    }

    @MainActor
    func testCancellationStopsTheInjectedPendingNavigationWithoutPublishingAResult() async throws {
        let backend = BrowserBackendFixture(); backend.holdOpen = true
        let agent = BrowserAgent(backend: backend)
        let operation = Task { try await agent.execute(["action": "open", "url": "https://example.com/"]) }
        let deadline = Date().addingTimeInterval(1)
        while !backend.isHeld, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(backend.isHeld)
        operation.cancel()
        do { _ = try await operation.value; XCTFail("Cancelled navigation must not publish page evidence") }
        catch is CancellationError { }
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertEqual(backend.opened.count, 1)
        backend.holdOpen = false
        let reopened = try json(await agent.execute(["action": "open", "url": "https://example.com/new"]))
        XCTAssertEqual(reopened["status"] as? String, "ready")
    }

    private func json(_ value: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }
}

@MainActor
private final class BrowserBackendFixture: BrowserAgentBackend {
    var page = BrowserAgentPage(url: "https://example.com/", text: "A public article.")
    var opened: [URL] = []
    var readCount = 0
    var stopCount = 0
    var holdOpen = false
    var navigatedURL: String?
    private var continuation: CheckedContinuation<BrowserAgentPage, Error>?
    var isHeld: Bool { continuation != nil }
    func open(_ url: URL) async throws -> BrowserAgentPage {
        opened.append(url)
        if holdOpen { return try await withCheckedThrowingContinuation { continuation = $0 } }
        var result = page; result.url = navigatedURL ?? url.absoluteString; return result
    }
    func read() async throws -> BrowserAgentPage { readCount += 1; return page }
    func stop() { stopCount += 1; let pending = continuation; continuation = nil; pending?.resume(throwing: CancellationError()) }
}
