import Foundation
import XCTest
@testable import Doppiko

final class WikipediaSourceTests: XCTestCase {
    func testExactEnglishTitleResolvesThroughTheRussianLanguageLinkAndCachesTextWithoutAPhoto() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WikiCardProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        WikiCardProtocol.reset()
        let library = GuidePhotoLibrary(session: session)
        let first = await library.article(for: "Bridge", language: "ru")
        let article = try XCTUnwrap(first)
        XCTAssertEqual(article.title, "Мост")
        XCTAssertEqual(article.extract, "Вступление к статье о мостах.")
        XCTAssertEqual(article.source.host, "ru.wikipedia.org")
        XCTAssertTrue(article.files.isEmpty)
        let before = WikiCardProtocol.calls()
        XCTAssertEqual(before, ["ru.wikipedia.org/Bridge", "en.wikipedia.org/Bridge", "ru.wikipedia.org/Мост"])
        _ = await library.article(for: "Bridge", language: "ru")
        XCTAssertEqual(WikiCardProtocol.calls(), before)
        let ambiguous = await library.article(for: "Mercury", language: "en")
        XCTAssertNil(ambiguous)
        let privateFile = await library.article(for: "/Users/person/private.jpg", language: "en")
        XCTAssertNil(privateFile)
        XCTAssertEqual(WikiCardProtocol.calls().count, before.count + 1)
    }
}

private final class WikiCardProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var requests: [String] = []
    static func reset() { lock.withLock { requests = [] } }
    static func calls() -> [String] { lock.withLock { requests } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let host = url.host, let title = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "titles" })?.value else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.withLock { Self.requests.append(host + "/" + title) }
        var page: [String: Any] = ["title": title, "ns": 0, "fullurl": "https://" + host + "/wiki/Test"]
        switch (host, title) {
        case ("ru.wikipedia.org", "Bridge"): page["missing"] = true
        case ("en.wikipedia.org", "Bridge"):
            page["extract"] = "A bridge."
            page["langlinks"] = [["lang": "ru", "title": "Мост"]]
        case ("ru.wikipedia.org", "Мост"): page["extract"] = "Вступление к статье о мостах."
        default:
            page["extract"] = "Different subjects may share this name."
            page["pageprops"] = ["disambiguation": ""]
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: ["query": ["pages": [page]]])
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
