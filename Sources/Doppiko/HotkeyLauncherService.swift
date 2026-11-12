import Darwin
import Foundation

/// Installs only Doppiko's own per-user launcher. The helper has no recording,
/// screen, Accessibility, API, or ordinary-key-monitoring responsibilities.
@MainActor
enum HotkeyLauncherService {
    static let label = "app.doppiko.hotkey-helper"

    static var isEnabled: Bool {
        do {
            guard let configuration = try ownedConfiguration(),
                  configuration["Label"] as? String == label,
                  let arguments = configuration["ProgramArguments"] as? [String],
                  arguments.count == 3, arguments[1] == "--app-path",
                  FileManager.default.isExecutableFile(atPath: arguments[0]) else { return false }
            return isLoaded
        } catch { return false }
    }

    static func enable(appURL: URL = Bundle.main.bundleURL) throws {
        let appURL = appURL.standardizedFileURL
        guard appURL.pathExtension == "app", let bundle = Bundle(url: appURL),
              bundle.bundleIdentifier == "app.doppiko.desktop" else {
            throw launcherError("Фоновый запуск доступен из установленного Doppiko.app.")
        }
        let helperURL = appURL.appendingPathComponent("Contents/Helpers/DoppikoHotkeyHelper")
        var helperInfo = stat()
        guard lstat(helperURL.path, &helperInfo) == 0,
              (helperInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw launcherError("В сборке отсутствует помощник запуска. Переустановите Doppiko.")
        }
        let revision = "\(helperInfo.st_ino)-\(helperInfo.st_size)-\(helperInfo.st_mtimespec.tv_sec)-\(helperInfo.st_mtimespec.tv_nsec)"
        let configuration: [String: Any] = [
            "Label": label,
            "ProgramArguments": [helperURL.path, "--app-path", appURL.path],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Background",
            "LimitLoadToSessionType": "Aqua",
            "ThrottleInterval": 3,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
            "DoppikoAppBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            "DoppikoHelperRevision": revision
        ]
        let oldConfiguration = try ownedConfiguration()
        if let oldConfiguration, NSDictionary(dictionary: oldConfiguration).isEqual(to: configuration), isLoaded {
            return
        }
        if isLoaded { try unload() }
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(),
                                               withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
        guard chmod(plistURL.path, mode_t(0o600)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // A previous explicit disable in launchd must not survive re-enabling
        // the app's preference. No other service's enabled state is changed.
        _ = try runLaunchctl(["enable", serviceTarget])
        let status = try runLaunchctl(["bootstrap", domainTarget, plistURL.path])
        guard status == 0 || isLoaded else {
            throw launcherError("macOS не запустила помощник горячей клавиши. Попробуйте включить его ещё раз.")
        }
    }

    static func disable() throws {
        // Refuse to replace or remove a symlink, foreign file, or differently
        // labelled service even if it happens to occupy our expected pathname.
        _ = try ownedConfiguration()
        if isLoaded { try unload() }
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }
    private static var domainTarget: String { "gui/\(getuid())" }
    private static var serviceTarget: String { "\(domainTarget)/\(label)" }

    private static func ownedConfiguration() throws -> [String: Any]? {
        var info = stat()
        if lstat(plistURL.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard info.st_uid == getuid(), (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw launcherError("Файл помощника запуска недоступен или принадлежит другому пользователю.")
        }
        let data = try Data(contentsOf: plistURL)
        guard let configuration = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              configuration["Label"] as? String == label else {
            throw launcherError("Файл помощника запуска занят другой конфигурацией.")
        }
        return configuration
    }

    private static var isLoaded: Bool {
        (try? runLaunchctl(["print", serviceTarget])) == 0
    }

    private static func unload() throws {
        let status = try runLaunchctl(["bootout", serviceTarget])
        guard status == 0 || !isLoaded else {
            throw launcherError("macOS не остановила помощник горячей клавиши.")
        }
    }

    @discardableResult
    private static func runLaunchctl(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private static func launcherError(_ message: String) -> NSError {
        NSError(domain: "Doppiko.HotkeyLauncher", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
