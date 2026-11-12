import AppKit
import Foundation
import UniformTypeIdentifiers

/// The host installs and opens a separate application. No camera session,
/// tracking code, Python environment or model is loaded into Doppiko.
@MainActor
final class AddonManager: ObservableObject {
    static let shared = AddonManager()
    static let releasePage = URL(string:"https://github.com/ozdoyev06/Doppiko/releases/tag/komek-v0.3.1")!
    @Published private(set) var installedURL: URL?
    @Published private(set) var version = ""
    @Published private(set) var isRunning = false
    @Published private(set) var isBusy = false
    @Published private(set) var status = ""
    @Published private(set) var error: String?
    let installDirectory: URL
    private var observers: [NSObjectProtocol] = []

    init(directory: URL? = nil) {
        installDirectory = directory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Doppiko Add-ons",isDirectory:true)
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didLaunchApplicationNotification,NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName:event,object:nil,queue:.main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            })
        }
        refresh()
    }
    deinit { observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver) }

    func refresh() {
        // Ignore development builds registered by Launch Services in a source
        // folder. An optional module is installed only in an Applications folder.
        let folders = [installDirectory,FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),URL(fileURLWithPath:"/Applications")]
        installedURL = folders.map { $0.appendingPathComponent(AddonPackage.appName) }.first { AddonPackage.info(at:$0) != nil }
        version = installedURL.flatMap { AddonPackage.info(at:$0)?["CFBundleShortVersionString"] as? String } ?? ""
        isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier:AddonPackage.bundleID).isEmpty
    }

    func download() { NSWorkspace.shared.open(Self.releasePage) }

    func choosePackage() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        let language = DoppikoUserProfile.load().language
        panel.title = language.text("Install Komek.AI", "Установить Komek.AI")
        panel.message = language.text("Choose the downloaded Komek.AI package (.zip or .app).", "Выберите скачанный пакет Komek.AI (.zip или .app).")
        panel.allowedContentTypes = [.applicationBundle,.zip]
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in self?.installLocal(url) }
        }
    }

    func installLocal(_ source: URL) {
        refresh()
        guard !isBusy else { return }
        guard !isRunning else { error = "Сначала остановите Komek.AI перед обновлением."; return }
        perform("Устанавливаю Komek.AI…") { [self] in
            let directory = installDirectory
            let destination = try await Task.detached(priority:.userInitiated) {
                try AddonPackage.install(source:source,directory:directory)
            }.value
            NSWorkspace.shared.noteFileSystemChanged(destination.path)
            status = "Установлено. Камера и управление включаются в окне Komek.AI."
        }
    }

    func launch() {
        refresh()
        guard !isBusy, let installedURL else { return }
        perform("Открываю Komek.AI…") { [self] in
            try await Task.detached(priority:.userInitiated) { try AddonPackage.validateApp(installedURL) }.value
            let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
                NSWorkspace.shared.openApplication(at:installedURL,configuration:configuration) { _,error in
                    if let error { continuation.resume(throwing:error) } else { continuation.resume() }
                }
            }
            status = "Окно Komek.AI открыто. Нажмите «Начать», когда будете готовы."
        }
    }

    func stop() {
        guard !isBusy else { return }
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier:AddonPackage.bundleID)
        if applications.allSatisfy({ $0.terminate() }) { status = "Останавливаю Komek.AI и камеру…" }
        else { error = "Остановите управление в окне Komek.AI и повторите." }
        refresh()
    }

    func uninstall() {
        refresh()
        guard !isBusy, let installedURL else { return }
        guard !isRunning else { error = "Сначала остановите Komek.AI."; return }
        perform("Удаляю дополнение…") { [self] in
            try await Task.detached(priority:.userInitiated) {
                try AddonPackage.validateApp(installedURL)
                guard NSRunningApplication.runningApplications(withBundleIdentifier:AddonPackage.bundleID).isEmpty else { throw AddonFailure("Сначала остановите Komek.AI.") }
                try FileManager.default.trashItem(at:installedURL,resultingItemURL:nil)
            }.value
            status = "Komek.AI перемещён в Корзину."
        }
    }

    func reveal() { if let installedURL { NSWorkspace.shared.activateFileViewerSelecting([installedURL]) } }

    private func perform(_ message: String, operation: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true; status = message; error = nil
        Task {
            defer { isBusy = false; refresh() }
            do { try await operation() }
            catch { self.error = error.localizedDescription; status = "" }
        }
    }
}
