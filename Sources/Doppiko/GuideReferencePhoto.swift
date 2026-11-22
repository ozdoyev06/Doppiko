import Foundation
import ImageIO

struct GuideReferencePhoto: Sendable {
    let data: Data
    let artist: String
    let license: String
    let source: URL
    let licenseURL: URL?
    var attribution: String { [artist, license, source.absoluteString, licenseURL?.absoluteString].compactMap { $0 }.joined(separator: " · ") }
}

/// Optional enrichment for an identified public place. Only a page title is queried.
/// No screenshot, description, local path, user identifier, or model-supplied URL is uploaded.
actor GuidePhotoLibrary {
    static let shared = GuidePhotoLibrary()
    private static let hosts: Set<String> = ["en.wikipedia.org", "commons.wikimedia.org", "upload.wikimedia.org", "thumb.wikimedia.org"]
    private let session: URLSession
    private var cache: [String: GuideReferencePhoto] = [:]
    private var order: [String] = []

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map { GuidePhotoLibrary.allowed($0) } == true ? request : nil)
        }
    }

    init(session: URLSession? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 9
        self.session = session ?? URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
    }

    static func title(_ raw: Any?) -> String? {
        guard let raw = raw as? String else { return nil }
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let permitted = CharacterSet.letters.union(.decimalDigits).union(.nonBaseCharacters)
            .union(CharacterSet(charactersIn: " ’'(),-.–"))
        guard (2...96).contains(title.count), title.unicodeScalars.allSatisfy(permitted.contains),
              title.unicodeScalars.contains(where: CharacterSet.letters.contains) else { return nil }
        return title
    }
    private static func allowed(_ url: URL) -> Bool {
        url.scheme == "https" && hosts.contains(url.host?.lowercased() ?? "") && url.user == nil && url.password == nil && url.port == nil
    }

    func photo(for publicTitle: String) async -> GuideReferencePhoto? {
        guard let title = Self.title(publicTitle) else { return nil }
        if let cached = cache[title] { return cached }
        do {
            let page = try await query(host: "en.wikipedia.org", fields: ["titles": title, "prop": "pageimages",
                "redirects": "1", "piprop": "name", "pilicense": "free"])
            guard let filename = page["pageimage"] as? String, filename.count <= 255 else { return nil }
            let file = try await query(host: "commons.wikimedia.org", fields: ["titles": "File:" + filename,
                "prop": "imageinfo", "iiprop": "url|extmetadata|mime", "iiurlwidth": "400",
                "iiextmetadatafilter": "Artist|LicenseShortName|LicenseUrl"])
            guard let info = (file["imageinfo"] as? [[String: Any]])?.first,
                  let mime = info["mime"] as? String, ["image/jpeg", "image/png", "image/webp"].contains(mime),
                  let thumbnail = (info["thumburl"] as? String).flatMap(URL.init(string:)), Self.allowed(thumbnail),
                  let source = (info["descriptionurl"] as? String).flatMap(URL.init(string:)), Self.allowed(source),
                  source.host == "commons.wikimedia.org",
                  let meta = info["extmetadata"] as? [String: [String: Any]],
                  let artistHTML = meta["Artist"]?["value"] as? String, let license = meta["LicenseShortName"]?["value"] as? String
            else { return nil }
            let artist = String(artistHTML.prefix(4000)).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !artist.isEmpty, !license.isEmpty else { return nil }
            let licenseURL = (meta["LicenseUrl"]?["value"] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
            let data = try await download(thumbnail, limit: 1_500_000)
            guard let image = CGImageSourceCreateWithData(data as CFData, nil),
                  let metadata = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any],
                  let w = metadata[kCGImagePropertyPixelWidth as String] as? Int, let h = metadata[kCGImagePropertyPixelHeight as String] as? Int,
                  (1...4096).contains(w), (1...4096).contains(h) else { return nil }
            let result = GuideReferencePhoto(data: data, artist: artist, license: license, source: source, licenseURL: licenseURL)
            try Task.checkCancellation()
            order.removeAll { $0 == title }
            cache[title] = result; order.append(title)
            if order.count > 12 { cache.removeValue(forKey: order.removeFirst()) }
            return result
        } catch { return nil } // The local subject and context photos are already available.
    }

    private func query(host: String, fields: [String: String]) async throws -> [String: Any] {
        var url = URLComponents()
        url.scheme = "https"; url.host = host; url.path = "/w/api.php"
        url.queryItems = (fields.merging(["action": "query", "format": "json", "formatversion": "2"]) { first, _ in first })
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let endpoint = url.url else { throw URLError(.badURL) }
        let data = try await download(endpoint, limit: 250_000)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let query = root["query"] as? [String: Any],
              let page = (query["pages"] as? [[String: Any]])?.first else { throw URLError(.cannotParseResponse) }
        return page
    }
    private func download(_ url: URL, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        guard Self.allowed(url) else { throw URLError(.unsupportedURL) }
        var req = URLRequest(url: url)
        req.setValue("Doppiko/0.21 (https://github.com/ozdoyev06/Doppiko)", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), response.expectedContentLength <= limit,
              response.url.map(Self.allowed) == true else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
}
