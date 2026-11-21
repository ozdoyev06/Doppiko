import Foundation

/// One upcoming cue. PCM stays silent until the cursor reaches its target.
@MainActor
final class PreparedPointSpeech {
    typealias Render = @MainActor (@escaping @MainActor (Data) -> Void) async throws -> Data
    private var buffered = Data()
    private var sink: (@MainActor (Data) -> Void)?
    private var renderTask: Task<Data, Error>?

    init(render: @escaping Render) {
        renderTask = Task { @MainActor [weak self] in
            try Task.checkCancellation()
            return try await render { [weak self] bytes in
                guard let self, !Task.isCancelled else { return }
                if let sink = self.sink { sink(bytes) }
                else { self.buffered.append(bytes) }
            }
        }
    }

    func play(into sink: @escaping @MainActor (Data) -> Void) async throws -> Data {
        try Task.checkCancellation()
        guard let task = renderTask else { throw CancellationError() }
        self.sink = sink
        if !buffered.isEmpty { sink(buffered); buffered.removeAll() }
        defer { self.sink = nil; renderTask = nil }
        return try await withTaskCancellationHandler(operation: { try await task.value },
                                                     onCancel: { task.cancel() })
    }

    func cancel() {
        renderTask?.cancel()
        renderTask = nil
        buffered.removeAll()
        sink = nil
    }
}
