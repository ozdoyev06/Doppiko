import Foundation
import Security

enum LocalFaceProfiles {
    struct Profile: Codable {
        let name: String
        let embedding: [Double]
    }

    private struct Reading: Decodable {
        let error: String?
        let embedding: [Double]?
    }

    enum Failure: LocalizedError {
        case setup, reading(String)
        var errorDescription: String? {
            switch self {
            case .setup: return "The optional local face models are unavailable."
            case .reading(let message): return message
            }
        }
    }

    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.doppiko.desktop.local-faces",
        kSecAttrAccount as String: "sface-int8-v1"
    ]

    static func read() throws -> [Profile] {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else { throw OpenAIError.keychain(status) }
        return try JSONDecoder().decode([Profile].self, from: data)
    }

    static func save(name: String, embedding: [Double]) throws {
        var profiles = try read()
        let sameName = profiles.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let profile = Profile(name: name, embedding: embedding)
        if let sameName { profiles[sameName] = profile }
        else if profiles.count < 12 { profiles.append(profile) }
        else { throw Failure.reading("Face profiles are full. Clear the old profiles in Settings.") }
        let data = try JSONEncoder().encode(profiles)
        let values = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(newItem as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw OpenAIError.keychain(status) }
    }

    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw OpenAIError.keychain(status) }
    }

    static func match(_ embedding: [Double], in profiles: [Profile]) -> String? {
        let scored = profiles.compactMap { profile -> (String, Double)? in
            guard profile.embedding.count == embedding.count else { return nil }
            return (profile.name, zip(profile.embedding, embedding).reduce(0) { $0 + $1.0 * $1.1 })
        }.sorted { $0.1 > $1.1 }
        // Conservative app thresholds. This is a familiarity cue, not authentication.
        guard let best = scored.first, best.1 >= 0.55,
              scored.count == 1 || best.1 - scored[1].1 >= 0.08 else { return nil }
        return best.0
    }

    static func embedding(frame: Data) async throws -> [Double] {
        guard let script = Bundle.main.url(forResource: "local-face", withExtension: "py") else { throw Failure.setup }
        let runtime = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Doppiko/FaceRuntime", isDirectory: true)
        let worker = Task.detached(priority: .userInitiated) {
            try await runWorker(script: script, runtime: runtime, frame: frame)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    private static func runWorker(script: URL, runtime: URL, frame: Data) async throws -> [Double] {
        guard let binary = try? String(contentsOf: runtime.appendingPathComponent("interpreter"), encoding: .utf8),
              binary.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: binary) else { throw Failure.setup }
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-s", script.path, runtime.path]
        process.environment = ["PATH": "/usr/bin:/bin", "PYTHONPATH": runtime.appendingPathComponent("python").path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: frame)
        try input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(8)
        while process.isRunning {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.reading("Local face matching timed out.") }
            try await Task.sleep(for: .milliseconds(30))
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0,
              let reading = try? JSONDecoder().decode(Reading.self, from: data) else { throw Failure.setup }
        if let error = reading.error { throw Failure.reading(error) }
        guard let vector = reading.embedding, vector.count == 128,
              vector.allSatisfy(\.isFinite) else { throw Failure.setup }
        return vector
    }
}
