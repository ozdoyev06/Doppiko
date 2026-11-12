import AppKit
import Foundation

/// Folder grants belong to an explicitly requested file operation. They are
/// separate from Accessibility and never rebind the service's logical roots.
@MainActor
final class FileAgentAccessBroker {
    private let defaults: UserDefaults
    private let persistenceEnabled: Bool
    private var operationID: UUID?
    private var generation = UUID()
    private var requestedLocations = Set<FileAgentLocation>()
    private var declinedLocations = Set<FileAgentLocation>()
    private var panel: NSOpenPanel?
    private var panelContinuation: CheckedContinuation<URL?, Never>?

    init(defaults: UserDefaults, persistenceEnabled: Bool) {
        self.defaults = defaults
        self.persistenceEnabled = persistenceEnabled
    }

    func beginOperation(_ id: UUID) {
        cancel()
        operationID = id
    }

    func cancel() {
        generation = UUID()
        operationID = nil
        requestedLocations.removeAll()
        declinedLocations.removeAll()
        let oldPanel = panel, continuation = panelContinuation
        panel = nil; panelContinuation = nil
        oldPanel?.cancel(nil)
        oldPanel?.orderOut(nil)
        continuation?.resume(returning: nil)
    }

    func execute(_ request: FileAgentRequest, using service: FileAgentService,
                 language: AppLanguage, mayRequestAccess: Bool) async -> FileAgentResult {
        guard let operation = operationID else { return cancelled(request, language: language) }
        let token = generation
        guard current(token, operation) else { return cancelled(request, language: language) }

        var scopedURLs: [URL] = []
        // Resources remain held while actor IO is in progress, including when
        // cancel() invalidates this operation on the UI actor during an await.
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
        for location in locations(for: request) {
            guard let expected = await service.rootURL(for: location) else { continue }
            guard current(token, operation) else { return cancelled(request, language: language) }
            if let scoped = loadBookmark(for: location, expected: expected, token: token, operation: operation) { scopedURLs.append(scoped) }
        }
        guard current(token, operation) else { return cancelled(request, language: language) }
        let result = await service.execute(request)
        guard current(token, operation) else { return cancelled(request, language: language, preserving: result) }
        guard result.status == .needsFolderAccess, let location = result.accessLocation,
              persistenceEnabled, mayRequestAccess, panel == nil,
              !requestedLocations.contains(location), !declinedLocations.contains(location),
              let expected = await service.rootURL(for: location) else { return result }
        guard current(token, operation) else { return cancelled(request, language: language, preserving: result) }
        requestedLocations.insert(location)
        let selected = await chooseFolder(expected: expected, location: location, language: language,
                                          token: token, operation: operation)
        guard current(token, operation) else { return cancelled(request, language: language, preserving: result) }
        guard let selected else {
            declinedLocations.insert(location)
            var denied = result
            denied.message = language.text("Folder access was not granted. No additional file operation was attempted.",
                                           "Доступ к папке не выдан. Повторная операция с файлами не выполнялась.")
            return denied
        }
        guard selected.isFileURL, canonical(selected) == canonical(expected) else {
            declinedLocations.insert(location)
            var denied = result
            denied.message = language.text("Choose the requested folder itself, not another folder or one of its subfolders. The file location was not changed.",
                                           "Нужна именно запрошенная папка, а не другая папка или её подпапка. Расположение файлов не изменено.")
            return denied
        }
        // An unsandboxed app may already have access and return false here.
        // Only successful starts need a matching stop; the same service still
        // verifies real permissions when retrying the authorized request.
        if selected.startAccessingSecurityScopedResource() { scopedURLs.append(selected) }
        if let bookmark = try? selected.bookmarkData(options: .withSecurityScope,
                                                    includingResourceValuesForKeys: nil, relativeTo: nil),
           current(token, operation) {
            defaults.set(bookmark, forKey: bookmarkKey(location))
        }
        guard current(token, operation) else { return cancelled(request, language: language, preserving: result) }
        // Retry exactly once. Conflict and partialFailure never enter this
        // path, and a second access failure is returned without another panel.
        let retried = await service.execute(request)
        guard current(token, operation) else { return cancelled(request, language: language, preserving: retried) }
        return retried
    }

    private func locations(for request: FileAgentRequest) -> [FileAgentLocation] {
        if request.action == .undo_move { return FileAgentLocation.allCases }
        if request.action == .move, request.location != request.destinationLocation {
            return [request.location, request.destinationLocation]
        }
        return [request.location]
    }

    /// Returns only resources whose start succeeded. A mismatched or invalid
    /// bookmark is ignored, never used to replace a Desktop/Documents root.
    private func loadBookmark(for location: FileAgentLocation, expected: URL, token: UUID, operation: UUID) -> URL? {
        guard persistenceEnabled, let data = defaults.data(forKey: bookmarkKey(location)), data.count <= 1_048_576 else { return nil }
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: data,
            options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil,
            bookmarkDataIsStale: &stale), resolved.isFileURL,
            canonical(resolved) == canonical(expected) else { return nil }
        let started = resolved.startAccessingSecurityScopedResource()
        if stale, let refreshed = try? resolved.bookmarkData(options: .withSecurityScope,
            includingResourceValuesForKeys: nil, relativeTo: nil), current(token, operation) {
            defaults.set(refreshed, forKey: bookmarkKey(location))
        }
        return started ? resolved : nil
    }

    private func chooseFolder(expected: URL, location: FileAgentLocation, language: AppLanguage,
                              token: UUID, operation: UUID) async -> URL? {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard current(token, operation), panel == nil else { continuation.resume(returning: nil); return }
                let chooser = NSOpenPanel()
                chooser.title = language.text("Doppiko · Folder access", "Doppiko · Доступ к папке")
                let name = folderName(location, language: language)
                chooser.message = language.text("Choose the “\(name)” folder to allow this file task. This grants access to files in that folder; it is separate from Accessibility.",
                                                "Выберите папку «\(name)», чтобы выполнить задачу с файлами. Это доступ к папке, а не разрешение «Универсальный доступ».")
                chooser.prompt = language.text("Allow Access", "Разрешить доступ")
                chooser.canChooseDirectories = true
                chooser.canChooseFiles = false
                chooser.allowsMultipleSelection = false
                chooser.canCreateDirectories = false
                chooser.resolvesAliases = true
                chooser.directoryURL = expected
                panel = chooser; panelContinuation = continuation
                NSApp.activate(ignoringOtherApps: true)
                chooser.begin { [weak self, weak chooser] response in
                    Task { @MainActor in
                        guard let self, let chooser, self.panel === chooser else { return }
                        let pending = self.panelContinuation
                        self.panel = nil; self.panelContinuation = nil
                        let accepted = self.current(token, operation) && response == .OK
                        pending?.resume(returning: accepted ? chooser.url : nil)
                    }
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, self.operationID == operation else { return }
                self.cancel()
            }
        })
    }

    private func current(_ token: UUID, _ operation: UUID) -> Bool {
        generation == token && operationID == operation && !Task.isCancelled
    }
    private func canonical(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }
    private func bookmarkKey(_ location: FileAgentLocation) -> String { "doppiko.fileAgent.folderBookmark.v1." + location.rawValue }
    private func folderName(_ location: FileAgentLocation, language: AppLanguage) -> String {
        switch location {
        case .desktop: return language.text("Desktop", "Рабочий стол")
        case .documents: return language.text("Documents", "Документы")
        case .downloads: return language.text("Downloads", "Загрузки")
        case .workspace: return language.text("Doppiko Workspace", "Рабочая папка Doppiko")
        }
    }
    private func cancelled(_ request: FileAgentRequest, language: AppLanguage,
                           preserving previous: FileAgentResult? = nil) -> FileAgentResult {
        var result = previous ?? FileAgentResult(action: request.action, status: .failed, message: "")
        if result.status != .partialFailure { result.status = .failed }
        result.message = language.text("File operation cancelled. Inspect any returned move transaction before repeating it.",
                                       "Операция с файлами отменена. Перед повтором проверьте возвращённую запись о перемещении.")
        return result
    }
}
