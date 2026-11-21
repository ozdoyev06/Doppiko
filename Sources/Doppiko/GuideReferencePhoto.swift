import Foundation
import ImageIO
import NaturalLanguage

struct GuideReferencePhoto: Sendable {
    let data: Data
    let artist: String
    let license: String
    let source: URL
    let licenseURL: URL?
    var attribution: String { [artist, license, source.absoluteString, licenseURL?.absoluteString].compactMap { $0 }.joined(separator: " · ") }
}

struct GuideArticle: Sendable {
    let title: String
    let extract: String
    let source: URL
    let files: [String]
    static let license = URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!
}

/// Only a model-identified public article title leaves the Mac. Thumbnails and credits are verified against Commons.
actor GuidePhotoLibrary {
    static let shared = GuidePhotoLibrary()
    private static let hosts: Set<String> = ["commons.wikimedia.org", "upload.wikimedia.org", "thumb.wikimedia.org"]
    private let session: URLSession
    private var cache: [String: GuideReferencePhoto] = [:]
    private var order: [String] = []
    private var articles: [String: GuideArticle] = [:]
    private var articleOrder: [String] = []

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
    private static func languageCode(_ code: String) -> Bool {
        code.range(of: #"^[a-z]{2,3}(?:-[a-z0-9]{2,8})?$"#, options: .regularExpression) != nil
    }
    static func language(for phrase: String, fallback: AppLanguage) -> String {
        guard phrase.count >= 18, let code = NLLanguageRecognizer.dominantLanguage(for: phrase)?.rawValue.lowercased(),
              languageCode(code) else { return fallback.rawValue }
        return code
    }
    private static func allowed(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil, url.port == nil else { return false }
        return hosts.contains(host) || (host.hasSuffix(".wikipedia.org") && languageCode(String(host.dropLast(".wikipedia.org".count))))
    }

    func article(for publicTitle: String, language: String) async -> GuideArticle? {
        guard let title = Self.title(publicTitle), Self.languageCode(language) else { return nil }
        let key = language + "/" + title
        if let result = articles[key] { return result }
        func lookup(_ title: String, _ lang: String) async throws -> [String: Any] {
            try await query(host: lang + ".wikipedia.org", fields: ["titles": title, "redirects": "1",
                "prop": "extracts|info|pageimages|images|pageprops|langlinks", "exintro": "1", "explaintext": "1", "exchars": "640",
                "inprop": "url", "piprop": "name", "pilicense": "free", "imlimit": "25", "ppprop": "disambiguation", "lllang": language])
        }
        func parse(_ page: [String: Any]) -> GuideArticle? {
            guard page["missing"] == nil, (page["ns"] as? Int) == 0,
                  (page["pageprops"] as? [String: Any])?["disambiguation"] == nil,
                  let extract = page["extract"] as? String, !extract.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let canonical = page["title"] as? String, let link = page["fullurl"] as? String,
                  let source = URL(string: link), Self.allowed(source), source.host?.hasSuffix(".wikipedia.org") == true else { return nil }
            let lead = page["pageimage"] as? String
            let embedded = (page["images"] as? [[String: Any]] ?? []).compactMap { item -> String? in
                guard let name = item["title"] as? String, let colon = name.firstIndex(of: ":") else { return nil }
                return String(name[name.index(after: colon)...])
            }
            let terms = canonical.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 }
            let candidates = embedded.filter { file in
                let name = file.lowercased()
                return [".jpg", ".jpeg", ".png", ".webp"].contains(where: name.hasSuffix) &&
                    !["flag of", "icon", "logo", "pictogram", "locator", "symbol", "commons-", "wikidata", "edit-"].contains(where: name.contains)
            }
            let related = candidates.filter { name in terms.contains { name.lowercased().contains($0) } }
            var seen = Set<String>()
            let files = ([lead].compactMap { $0 } + related + candidates).filter { $0.count <= 255 && seen.insert($0).inserted }
            return .init(title: canonical, extract: extract, source: source, files: Array(files.prefix(5)))
        }
        do {
            let local = try await lookup(title, language)
            var result = parse(local)
            if result == nil, language != "en", local["missing"] != nil {
                let english = try await lookup(title, "en")
                if let linked = (english["langlinks"] as? [[String: Any]])?.first?["title"] as? String {
                    result = parse(try await lookup(linked, language))
                }
                if result == nil { result = parse(english) }
            }
            guard let result else { return nil }
            try Task.checkCancellation()
            articles[key] = result
            articleOrder.removeAll { $0 == key }; articleOrder.append(key)
            if articleOrder.count > 32 { articles.removeValue(forKey: articleOrder.removeFirst()) }
            return result
        } catch { return nil }
    }

    func photo(for publicTitle: String) async -> GuideReferencePhoto? {
        guard let article = await article(for: publicTitle, language: "en") else { return nil }
        for file in article.files {
            if let image = await photo(file: file) { return image }
        }
        return nil
    }

    func photo(file filename: String) async -> GuideReferencePhoto? {
        guard !Task.isCancelled, !filename.isEmpty, filename.count <= 255 else { return nil }
        if let cached = cache[filename] { return cached }
        do {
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
            order.removeAll { $0 == filename }
            cache[filename] = result; order.append(filename)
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
