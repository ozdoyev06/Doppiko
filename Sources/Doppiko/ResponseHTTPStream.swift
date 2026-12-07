import Foundation
import Darwin

enum ResponseTransportTrace {
    static func note(_ stage: String) {
        guard let flag = getenv("DOPPIKO_TRANSPORT_TRACE"), flag.pointee == 49 else { return }
        let bytes = Array(("TRANSPORT_STAGE " + stage + "\n").utf8)
        bytes.withUnsafeBytes { _ = Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count) }
    }
}

/// Delegate-backed streaming works with injected URLProtocol configurations as
/// well as real HTTP. A coalesced notification stream avoids one Swift Task or
/// queued event per byte when a server/fixture delivers very small fragments.
final class ResponseHTTPStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Batch {
        let response: HTTPURLResponse?
        let data: Data
        let completion: Result<Void, Error>?
    }
    let events: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var pendingResponse: HTTPURLResponse?
    private var pendingData = Data()
    private var completion: Result<Void, Error>?
    private var bodyBytes = 0
    private var idleWatchdog: DispatchWorkItem?
    private var hardWatchdog: DispatchWorkItem?
    private var watchdogGeneration = 0
    private let watchdogQueue = DispatchQueue(label: "app.doppiko.response-idle-watchdog")
    var receivedBytes: Int { lock.withLock { bodyBytes } }

    init(configuration: URLSessionConfiguration) {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        events = pair.stream; signal = pair.continuation
        self.configuration = configuration
        super.init()
        signal.onTermination = { @Sendable [weak self] _ in self?.cancel() }
    }

    func start(_ request: URLRequest, hardTimeout: TimeInterval = 120) {
        ResponseTransportTrace.note("delegate.start.enter")
        guard hardTimeout.isFinite, hardTimeout > 0 else {
            finish(.failure(OpenAIError.timeout), cancelling: true)
            return
        }
        // URLRequest.timeoutInterval is an inactivity timeout on streamed
        // responses. Give the session a resource deadline as well, so a server
        // that keeps the connection alive with heartbeats cannot hold the UI
        // in "Thinking" forever if the watchdog queue is delayed.
        var boundedRequest = request
        boundedRequest.timeoutInterval = min(request.timeoutInterval, hardTimeout)
        let boundedConfiguration = configuration.copy() as! URLSessionConfiguration
        boundedConfiguration.timeoutIntervalForRequest = min(configuration.timeoutIntervalForRequest, hardTimeout)
        boundedConfiguration.timeoutIntervalForResource = min(configuration.timeoutIntervalForResource, hardTimeout)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        let session = URLSession(configuration: boundedConfiguration, delegate: self, delegateQueue: queue)
        ResponseTransportTrace.note("delegate.session.created")
        let task = session.dataTask(with: boundedRequest)
        ResponseTransportTrace.note("delegate.task.created")
        let allowed = lock.withLock { () -> Bool in
            guard completion == nil, self.task == nil else { return false }
            self.session = session; self.task = task
            return true
        }
        if allowed {
            let hard = DispatchWorkItem { [weak self] in
                self?.finish(.failure(OpenAIError.timeout), cancelling: true)
            }
            let scheduled = lock.withLock { () -> Bool in
                guard completion == nil else { return false }
                hardWatchdog = hard
                return true
            }
            if scheduled { watchdogQueue.asyncAfter(deadline: .now() + hardTimeout, execute: hard) }
            resetIdleWatchdog()
            task.resume()
            ResponseTransportTrace.note("delegate.task.resumed")
        } else { session.invalidateAndCancel() }
    }

    func take() -> Batch {
        lock.withLock {
            let batch = Batch(response: pendingResponse, data: pendingData, completion: completion)
            pendingResponse = nil; pendingData = Data()
            return batch
        }
    }

    /// Completes the notification stream even when no HTTP headers arrived.
    /// Cancellation must never leave an awaiting caller's continuation open.
    func cancel() { finish(.failure(CancellationError()), cancelling: true) }

    private func resetIdleWatchdog() {
        let work: DispatchWorkItem? = lock.withLock {
            guard completion == nil else { return nil }
            idleWatchdog?.cancel()
            watchdogGeneration += 1
            let generation = watchdogGeneration
            let work = DispatchWorkItem { [weak self] in
                self?.finish(.failure(OpenAIError.timeout), cancelling: true, watchdogGeneration: generation)
            }
            idleWatchdog = work
            return work
        }
        if let work { watchdogQueue.asyncAfter(deadline: .now() + 60, execute: work) }
    }

    private func finish(_ result: Result<Void, Error>, cancelling: Bool = false, watchdogGeneration: Int? = nil) {
        let resources = lock.withLock { () -> (URLSession?, URLSessionDataTask?)? in
            guard completion == nil else { return nil }
            if let watchdogGeneration, watchdogGeneration != self.watchdogGeneration { return nil }
            completion = result
            idleWatchdog?.cancel(); idleWatchdog = nil
            hardWatchdog?.cancel(); hardWatchdog = nil
            let resources = (session, task)
            session = nil; task = nil
            return resources
        }
        guard let resources else { return }
        signal.yield(()); signal.finish()
        if cancelling { resources.1?.cancel(); resources.0?.invalidateAndCancel() }
        else { resources.0?.finishTasksAndInvalidate() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        ResponseTransportTrace.note("delegate.response")
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(OpenAIError.invalidResponse), cancelling: true); return
        }
        let allowed = lock.withLock { () -> Bool in
            guard completion == nil else { return false }
            pendingResponse = http; return true
        }
        if allowed { resetIdleWatchdog(); signal.yield(()); completionHandler(.allow) } else { completionHandler(.cancel) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let result = lock.withLock { () -> Int in
            guard completion == nil else { return 0 }
            guard data.count <= 8_000_000 - bodyBytes else { bodyBytes = 8_000_001; return -1 }
            bodyBytes += data.count
            pendingData.append(data)
            return 1
        }
        if result < 0 { finish(.failure(OpenAIError.inputLimit), cancelling: true) }
        else if result > 0 { resetIdleWatchdog(); signal.yield(()) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        ResponseTransportTrace.note("delegate.complete")
        if let error { finish(.failure(error)) } else { finish(.success(())) }
    }
}
