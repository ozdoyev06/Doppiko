import AppKit
import Foundation

struct ApplicationCandidate: Equatable, Sendable {
    let name: String
    let bundleID: String
    let url: URL
    var processID: Int32? = nil
}

struct ApplicationLaunchReceipt: Equatable, Sendable {
    let name: String
    let bundleID: String
    let url: URL
    let processID: Int32
}

enum ApplicationAgentError: LocalizedError {
    case invalidArguments, notFound(String), ambiguous(String), launchUnverified(String)
    var errorDescription: String? {
        switch self {
        case .invalidArguments: return "Use app_action search or launch with a nonempty application name or bundle ID, never a path, URL or command."
        case .notFound(let report), .ambiguous(let report), .launchUnverified(let report): return report
        }
    }
}

/// App identity comes from installed bundles and native launch receipts, never
/// a guessed identifier. Discovery does not activate apps or require AX access.
@MainActor
final class ApplicationAgent {
    typealias Catalog = @MainActor (String) async throws -> [ApplicationCandidate]
    typealias Launcher = @MainActor (ApplicationCandidate) async throws -> ApplicationLaunchReceipt
    static let shared = ApplicationAgent()
    static let schemas: [[String: Any]] = [[
        "type": "function", "name": "app_action",
        "description": "Find or launch a locally installed Mac application by its display name or exact bundle ID. search is read-only and returns factual names, bundle IDs and running PIDs. Use search when an app identifier is unknown or open_app failed; never invent a bundle ID or ask the user to find one. launch opens only a unique exact normalized name, exact bundle ID or known alias. Ambiguous or missing matches return actual candidates without opening anything. No arbitrary paths, URLs, executables or keyboard input.",
        "parameters": ["type": "object", "properties": [
            "action": ["type": "string", "enum": ["search", "launch"]],
            "query": ["type": "string", "description": "Application display name (for example Motor Coast or Calculator), or an exact bundle ID returned by search."]
        ], "required": ["action", "query"], "additionalProperties": false]
    ]]

    private let catalog: Catalog
    private let launcher: Launcher
    init(catalog: Catalog? = nil, launcher: Launcher? = nil) {
        self.catalog = catalog ?? Self.nativeCatalog
        self.launcher = launcher ?? Self.nativeLaunch
    }

    func execute(_ arguments: [String: Any]) async throws -> String {
        guard Set(arguments.keys) == ["action", "query"],
              let action = arguments["action"] as? String, ["search", "launch"].contains(action),
              let rawQuery = arguments["query"] as? String else { throw ApplicationAgentError.invalidArguments }
        if action == "launch" { return try await launch(rawQuery) }
        let query = try Self.validated(rawQuery)
        try Task.checkCancellation()
        let applications = Self.unique(try await catalog(query))
        try Task.checkCancellation()
        let candidates = Self.related(query, applications: applications)
        return Self.report(action: "search", status: candidates.isEmpty ? "not_found" : "found",
                           query: query, candidates: candidates, exactCount: Self.exact(query, applications: applications).count)
    }

    func launch(_ rawQuery: String, beforeLaunch: (@MainActor () throws -> Void)? = nil) async throws -> String {
        let query = try Self.validated(rawQuery)
        try Task.checkCancellation()
        let applications = Self.unique(try await catalog(query))
        try Task.checkCancellation()
        let exact = Self.exact(query, applications: applications)
        guard !exact.isEmpty else {
            let related = Self.related(query, applications: applications)
            throw ApplicationAgentError.notFound(Self.report(action: "launch", status: "not_found", query: query,
                candidates: related.isEmpty ? applications : related, exactCount: 0))
        }
        guard exact.count == 1 else {
            throw ApplicationAgentError.ambiguous(Self.report(action: "launch", status: "ambiguous", query: query,
                                                            candidates: exact, exactCount: exact.count))
        }
        let selected = exact[0]
        try Task.checkCancellation()
        try beforeLaunch?()
        let receipt = try await launcher(selected)
        try Task.checkCancellation()
        guard receipt.processID > 0, receipt.bundleID.caseInsensitiveCompare(selected.bundleID) == .orderedSame,
              receipt.url.isFileURL, receipt.url.pathExtension.lowercased() == "app" else {
            throw ApplicationAgentError.launchUnverified(Self.report(action: "launch", status: "launch_unverified",
                query: query, candidates: [selected], exactCount: 1))
        }
        return Self.json(["action": "launch", "status": "launched", "succeeded": true, "query": query,
            "application": ["name": receipt.name, "bundleID": receipt.bundleID, "path": receipt.url.path,
                            "processID": receipt.processID],
            "requiresObservation": true, "taskComplete": false])
    }

    nonisolated static let aliases = [
        "калькулятор": "com.apple.calculator", "calculator": "com.apple.calculator",
        "сафари": "com.apple.Safari", "safari": "com.apple.Safari",
        "заметки": "com.apple.Notes", "notes": "com.apple.Notes",
        "textedit": "com.apple.TextEdit", "finder": "com.apple.finder",
        "motorcoast": "app.zanderrroff.motorcoast.mac", "motorquast": "app.zanderrroff.motorcoast.mac",
        "моторкоаст": "app.zanderrroff.motorcoast.mac", "моторкост": "app.zanderrroff.motorcoast.mac",
        "моторкваст": "app.zanderrroff.motorcoast.mac", "motorquest": "app.zanderrroff.motorcoast.mac",
        "моторквест": "app.zanderrroff.motorcoast.mac"
    ]
    private static func validated(_ value: String) throws -> String {
        let query = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 160, query.utf8.count <= 640,
              !query.contains("/"), !query.contains("\\"), !query.contains(":"),
              !query.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !normalized(query).isEmpty else { throw ApplicationAgentError.invalidArguments }
        return query
    }
    private static func normalized(_ value: String) -> String {
        var name = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasSuffix(".app") { name.removeLast(4) }
        return String(name.filter { $0.isLetter || $0.isNumber })
    }
    private static func unique(_ values: [ApplicationCandidate]) -> [ApplicationCandidate] {
        var paths: [String: ApplicationCandidate] = [:]
        for candidate in values.prefix(512) where candidate.url.isFileURL
            && candidate.url.pathExtension.lowercased() == "app" && !candidate.name.isEmpty && !candidate.bundleID.isEmpty {
            let key = candidate.url.standardizedFileURL.path
            if paths[key]?.processID == nil { paths[key] = candidate }
        }
        return paths.values.sorted { ($0.name.localizedCaseInsensitiveCompare($1.name) == .orderedSame)
            ? $0.url.path < $1.url.path : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    private static func exact(_ query: String, applications: [ApplicationCandidate]) -> [ApplicationCandidate] {
        let name = normalized(query)
        // Speech may turn Motor Coast into MotorQuest. An installed title with
        // that literal name takes precedence over this pronunciation fallback.
        if name == "motorquest" || name == "моторквест" {
            let literal = applications.filter { normalized($0.name) == name || normalized($0.url.deletingPathExtension().lastPathComponent) == name }
            if !literal.isEmpty { return literal }
        }
        let alias = aliases[name]
        return applications.filter {
            $0.bundleID.caseInsensitiveCompare(query) == .orderedSame
                || (alias != nil ? $0.bundleID.caseInsensitiveCompare(alias!) == .orderedSame
                    : normalized($0.name) == name || normalized($0.url.deletingPathExtension().lastPathComponent) == name)
        }
    }
    private static func related(_ query: String, applications: [ApplicationCandidate]) -> [ApplicationCandidate] {
        let exact = exact(query, applications: applications)
        let exactPaths = Set(exact.map { $0.url.path })
        let name = normalized(query)
        let ignored: Set<String> = ["com", "app", "org", "net", "mac", "example"]
        let tokens = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count >= 3 && !ignored.contains($0) }
        return exact + applications.filter { app in
            guard !exactPaths.contains(app.url.path) else { return false }
            return normalized(app.name).contains(name) || app.bundleID.lowercased().contains(query.lowercased())
                || tokens.contains { token in
                    normalized(app.name).contains(normalized(token))
                        || aliases[normalized(token)]?.caseInsensitiveCompare(app.bundleID) == .orderedSame
                }
        }
    }
    private static func report(action: String, status: String, query: String,
                               candidates: [ApplicationCandidate], exactCount: Int) -> String {
        json(["action": action, "status": status, "query": query, "exactMatchCount": exactCount,
              "launchRequiresUniqueExactMatch": true, "truncated": candidates.count > 8,
              "candidates": candidates.prefix(8).map { candidate -> [String: Any] in
                  var value: [String: Any] = ["name": candidate.name, "bundleID": candidate.bundleID,
                                             "path": candidate.url.path, "running": candidate.processID != nil]
                  if let pid = candidate.processID { value["processID"] = pid }
                  return value
              }])
    }
    private static func json(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "{\"status\":\"encoding_failed\"}" }
        return text
    }

    private static func nativeCatalog(_ query: String) async throws -> [ApplicationCandidate] {
        let workspace = NSWorkspace.shared
        var applications = workspace.runningApplications.prefix(256).compactMap { app -> ApplicationCandidate? in
            guard !app.isTerminated, let url = app.bundleURL,
                  var candidate = NativeApplicationCatalog.candidate(at: url) else { return nil }
            candidate.processID = app.processIdentifier
            return candidate
        }
        let bundle = aliases[normalized(query)] ?? query
        if let url = workspace.urlForApplication(withBundleIdentifier: bundle),
           let candidate = NativeApplicationCatalog.candidate(at: url) { applications.append(candidate) }
        if let path = workspace.fullPath(forApplication: query),
           let candidate = NativeApplicationCatalog.candidate(at: URL(fileURLWithPath: path)) { applications.append(candidate) }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                     URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                     home.appendingPathComponent("Applications", isDirectory: true),
                     home.appendingPathComponent("Desktop", isDirectory: true)]
        let scan = Task.detached(priority: .utility) { try NativeApplicationCatalog.scan(roots: roots) }
        applications += try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
        try Task.checkCancellation()
        return applications
    }
    nonisolated static func discoverApplications(in roots: [URL]) throws -> [ApplicationCandidate] {
        try NativeApplicationCatalog.scan(roots: roots)
    }
    private static func nativeLaunch(_ candidate: ApplicationCandidate) async throws -> ApplicationLaunchReceipt {
        try Task.checkCancellation()
        guard let current = NativeApplicationCatalog.candidate(at: candidate.url),
              current.bundleID == candidate.bundleID else {
            throw ApplicationAgentError.notFound(report(action: "launch", status: "application_changed",
                query: candidate.name, candidates: [], exactCount: 0))
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: current.url, configuration: configuration)
        try Task.checkCancellation()
        guard !app.isTerminated, let bundle = app.bundleIdentifier, let url = app.bundleURL else {
            throw ApplicationAgentError.launchUnverified(report(action: "launch", status: "launch_unverified",
                query: candidate.name, candidates: [candidate], exactCount: 1))
        }
        return ApplicationLaunchReceipt(name: app.localizedName ?? current.name, bundleID: bundle,
                                        url: url, processID: app.processIdentifier)
    }
}

/// Bounded shallow discovery; never recurse into an application or a build/
/// backup tree. Bundle metadata is read, never loaded as executable code.
private enum NativeApplicationCatalog {
    static func candidate(at source: URL) -> ApplicationCandidate? {
        let url = source.standardizedFileURL
        guard url.isFileURL, url.pathExtension.lowercased() == "app", !excluded(url),
              let resources = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              resources.isDirectory == true, resources.isSymbolicLink != true,
              let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier, !identifier.isEmpty else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        guard !name.isEmpty else { return nil }
        return ApplicationCandidate(name: name, bundleID: identifier, url: url)
    }
    static func scan(roots: [URL]) throws -> [ApplicationCandidate] {
        var result: [ApplicationCandidate] = [], examined = 0
        var pending = roots.map { ($0, 0) }
        while !pending.isEmpty, examined < 2000, result.count < 256 {
            try Task.checkCancellation()
            let (root, depth) = pending.removeFirst()
            guard !excluded(root), let entries = FileManager.default.enumerator(at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { continue }
            while let url = entries.nextObject() as? URL, examined < 2000, result.count < 256 {
                examined += 1
                try Task.checkCancellation()
                guard !excluded(url) else { continue }
                if url.pathExtension.lowercased() == "app" {
                    if let app = candidate(at: url) { result.append(app) }
                } else if depth < 2, url.lastPathComponent.caseInsensitiveCompare("Utilities") == .orderedSame,
                          let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                          values.isDirectory == true, values.isSymbolicLink != true { pending.append((url, depth + 1)) }
            }
        }
        return result
    }
    private static func excluded(_ url: URL) -> Bool {
        let components = url.pathComponents.dropFirst().map { $0.lowercased() }
        guard !components.contains(where: { $0.hasPrefix(".") || ["backups", "backup", "doppiko builds"].contains($0) }) else { return true }
        return components.dropLast().contains { $0.hasSuffix(".app") }
    }
}
