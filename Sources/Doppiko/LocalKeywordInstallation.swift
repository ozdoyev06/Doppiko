import Darwin
import Foundation

extension LocalKeywordResources {
    /// Called only when the user-enabled wake listener selects the local
    /// fallback. Installation never opens a microphone or uses an API key.
    func ensureModel(onStatus: @escaping @MainActor (String) -> Void) async throws {
        try await LocalKeywordModelInstaller.shared.ensure(self, onStatus: onStatus)
    }
}

enum LocalKeywordInstallationPolicy {
    static func acceptsRedirect(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil && url.password == nil
    }
    static func acceptsTransfer(bytes: Int64, expected: Int64?) -> Bool {
        bytes >= 0 && bytes <= Int64(LocalKeywordResources.modelBytes)
            && (expected == nil || expected == -1 || expected == Int64(LocalKeywordResources.modelBytes))
    }
}

private actor LocalKeywordModelInstaller {
    static let shared = LocalKeywordModelInstaller()
    private struct Installation {
        let id: UUID
        let modelPath: String
        let task: Task<Void, Error>
        var waiters: Set<UUID>
    }
    private var pending: Installation?

    func ensure(_ resources: LocalKeywordResources, onStatus: @escaping @MainActor (String) -> Void) async throws {
        guard FileManager.default.isExecutableFile(atPath: resources.helperURL.path) else {
            throw LocalKeywordError.installationRequired
        }
        if FileManager.default.fileExists(atPath: resources.modelURL.path) {
            try await Task.detached(priority: .utility) { try resources.validateModel() }.value
            try Task.checkCancellation()
            return
        }
        let waiter = UUID()
        let installation: UUID
        let task: Task<Void, Error>
        if var current = pending, !current.task.isCancelled, current.modelPath == resources.modelURL.path {
            current.waiters.insert(waiter)
            pending = current
            installation = current.id; task = current.task
        } else {
            let id = UUID()
            let created = Task { try await Self.install(resources, onStatus: onStatus) }
            pending = .init(id: id, modelPath: resources.modelURL.path, task: created, waiters: [waiter])
            installation = id; task = created
        }
        do {
            try await withTaskCancellationHandler {
                try await task.value
                try Task.checkCancellation()
            } onCancel: {
                Task { await self.removeWaiter(waiter, installation: installation, cancelIfEmpty: true) }
            }
            removeWaiter(waiter, installation: installation, cancelIfEmpty: false)
        } catch {
            removeWaiter(waiter, installation: installation, cancelIfEmpty: false)
            throw error
        }
    }

    private func removeWaiter(_ waiter: UUID, installation: UUID, cancelIfEmpty: Bool) {
        guard var current = pending, current.id == installation else { return }
        current.waiters.remove(waiter)
        if current.waiters.isEmpty {
            if cancelIfEmpty { current.task.cancel() }
            pending = nil
        } else { pending = current }
    }

    private static func privateDirectory(for destination: URL) throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let app = support.appendingPathComponent("Doppiko", isDirectory: true)
        let voice = app.appendingPathComponent("Voice", isDirectory: true)
        guard destination.standardizedFileURL == voice.appendingPathComponent("ggml-tiny-q5_1.bin").standardizedFileURL else {
            throw LocalKeywordError.invalidModel
        }
        for directory in [app, voice] {
            var metadata = stat()
            if lstat(directory.path, &metadata) != 0 {
                guard errno == ENOENT else { throw LocalKeywordError.invalidModel }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                         attributes: [.posixPermissions: 0o700])
                guard lstat(directory.path, &metadata) == 0 else { throw LocalKeywordError.invalidModel }
            }
            guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), metadata.st_uid == getuid() else {
                throw LocalKeywordError.invalidModel
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        return voice
    }

    private static func install(_ resources: LocalKeywordResources,
                                onStatus: @escaping @MainActor (String) -> Void) async throws {
        let directory = try privateDirectory(for: resources.modelURL)
        let temporary = directory.appendingPathComponent(".wake-model-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: temporary) }
        await onStatus("Downloading offline voice activation (31 MB)")
        let transfer = LocalKeywordModelDownload(destination: temporary)
        try await transfer.download()
        try Task.checkCancellation()
        await onStatus("Preparing offline voice activation")
        let staged = LocalKeywordResources(helperURL: resources.helperURL, modelURL: temporary)
        try await Task.detached(priority: .utility) { try staged.validateModel() }.value
        try Task.checkCancellation()
        // Refuse replacement: an independently completed install is validated,
        // and an unexpected file is left intact rather than overwritten.
        if renamex_np(temporary.path, resources.modelURL.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST else { throw LocalKeywordError.invalidModel }
            try await Task.detached(priority: .utility) { try resources.validateModel() }.value
        }
    }
}

/// URLSession's download delegate enforces the byte ceiling while receiving,
/// before the temporary file can grow beyond the pinned model's expected size.
private final class LocalKeywordModelDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destination: URL
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    private var finished = false
    private var staged = false
    private var failure: Error?

    init(destination: URL) { self.destination = destination }

    func download() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpCookieStorage = nil
                configuration.httpShouldSetCookies = false
                configuration.urlCredentialStorage = nil
                configuration.timeoutIntervalForRequest = 30
                configuration.timeoutIntervalForResource = 120
                let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
                var request = URLRequest(url: LocalKeywordResources.modelDownloadURL)
                request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
                let task = session.downloadTask(with: request)
                let start = lock.withLock { () -> Bool in
                    guard !cancelled else { return false }
                    self.continuation = continuation; self.session = session; self.task = task
                    return true
                }
                if start { task.resume() }
                else { session.invalidateAndCancel(); continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: { self.cancel() }
    }

    private func cancel() {
        let task = lock.withLock { () -> URLSessionDownloadTask? in cancelled = true; return self.task }
        task?.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, LocalKeywordInstallationPolicy.acceptsRedirect(url) else {
            lock.withLock { failure = LocalKeywordError.invalidModel }
            completionHandler(nil); task.cancel(); return
        }
        var clean = URLRequest(url: url)
        clean.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        completionHandler(clean)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard LocalKeywordInstallationPolicy.acceptsTransfer(bytes: totalBytesWritten,
                                                              expected: totalBytesExpectedToWrite) else {
            lock.withLock { failure = LocalKeywordError.invalidModel }
            downloadTask.cancel(); return
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard lock.withLock({ !cancelled && !finished }),
                  let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                throw LocalKeywordError.installationRequired
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == Int64(LocalKeywordResources.modelBytes) else {
                throw LocalKeywordError.invalidModel
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: location.path)
            try FileManager.default.moveItem(at: location, to: destination)
            lock.withLock { staged = true }
        } catch { lock.withLock { failure = error } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?) in
            guard !finished else { return (nil, nil) }
            finished = true
            let continuation = self.continuation; self.continuation = nil
            let outcome: Error?
            if cancelled { outcome = CancellationError() }
            else { outcome = failure ?? error ?? (staged ? nil : LocalKeywordError.invalidModel) }
            self.task = nil; self.session = nil
            return (continuation, outcome)
        }
        session.finishTasksAndInvalidate()
        if let error = result.1 { result.0?.resume(throwing: error) }
        else { result.0?.resume() }
    }
}
