import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

struct AddonRelease: Codable, Equatable {
    let id: String
    let version: String
    let downloadURL: URL
    let sha256: String
    let byteCount: Int64
    let teamIdentifier: String

    func validate(expectedTeam: String) throws {
        guard id == AddonPackage.bundleID, !version.isEmpty,
              downloadURL.scheme?.lowercased() == "https", downloadURL.host != nil,
              downloadURL.user == nil, downloadURL.password == nil,
              sha256.count == 64, sha256.allSatisfy({ $0.isHexDigit }),
              byteCount > 0, byteCount <= AddonPackage.maximumBytes,
              !expectedTeam.isEmpty, teamIdentifier == expectedTeam else {
            throw AddonFailure("Каталог содержит недопустимый адрес, размер, SHA-256 или издателя.")
        }
    }
}

struct AddonFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Restrictive package format: one .app, regular files/directories, no symlinks or ZIP64.
/// Never runs downloaded installers, shell scripts, or removes Gatekeeper metadata.
enum AddonPackage {
    static let bundleID = "ai.komek.headcontrol"
    static let appName = "Komek.AI Head Control.app"
    static let maximumBytes: Int64 = 128 * 1_024 * 1_024
    static let maximumArchiveEntries = 4_096

    static func checkedArchivePaths(_ data: Data) throws -> [String] {
        func u16(_ p: Int) -> Int { Int(data[p]) | Int(data[p + 1]) << 8 }
        func u32(_ p: Int) -> UInt32 { UInt32(data[p]) | UInt32(data[p + 1]) << 8 | UInt32(data[p + 2]) << 16 | UInt32(data[p + 3]) << 24 }
        guard data.count >= 22 else { throw AddonFailure("Повреждённый ZIP-пакет.") }
        guard data.count <= maximumBytes else { throw AddonFailure("ZIP превышает 128 МБ.") }
        let low = max(0, data.count - 65_557)
        guard let end = stride(from: data.count - 22, through: low, by: -1).first(where: {
            u32($0) == 0x06054b50 && $0 + 22 + u16($0 + 20) == data.count
        }) else { throw AddonFailure("ZIP не содержит корректного оглавления.") }
        let entries = u16(end + 10)
        guard u16(end + 4) == 0, u16(end + 6) == 0, u16(end + 8) == entries,
              entries > 0, entries < 65_535, u32(end + 12) != UInt32.max,
              u32(end + 16) != UInt32.max else { throw AddonFailure("Многотомные ZIP и ZIP64 не поддерживаются.") }
        guard entries <= maximumArchiveEntries else { throw AddonFailure("ZIP содержит слишком много файлов (не более 4096).") }
        var position = Int(u32(end + 16))
        let centralEnd = position + Int(u32(end + 12))
        guard position >= 0, centralEnd <= end else { throw AddonFailure("Повреждённое оглавление ZIP.") }
        var paths: [String] = [], seen = Set<String>(), expanded: Int64 = 0
        for _ in 0..<entries {
            guard position + 46 <= centralEnd, u32(position) == 0x02014b50 else { throw AddonFailure("Повреждённая запись ZIP.") }
            let nameCount = u16(position + 28), extraCount = u16(position + 30), commentCount = u16(position + 32)
            let next = position + 46 + nameCount + extraCount + commentCount
            guard next <= centralEnd, u16(position + 8) & 1 == 0,
                  u16(position + 34) == 0, u32(position + 20) != UInt32.max, u32(position + 24) != UInt32.max,
                  let name = String(data: data[(position + 46)..<(position + 46 + nameCount)], encoding: .utf8) else {
                throw AddonFailure("Шифрованный или повреждённый ZIP не поддерживается.")
            }
            let local = Int(u32(position + 42))
            guard local + 30 <= Int(u32(end + 16)), u32(local) == 0x04034b50,
                  u16(local + 6) == u16(position + 8), u16(local + 8) == u16(position + 10) else {
                throw AddonFailure("Локальная запись ZIP не совпадает с оглавлением.")
            }
            let localNameCount = u16(local + 26), localExtraCount = u16(local + 28)
            let payloadStart = local + 30 + localNameCount + localExtraCount
            let payloadEnd = payloadStart + Int(u32(position + 20))
            guard payloadStart <= Int(u32(end + 16)), payloadEnd <= Int(u32(end + 16)),
                  localNameCount == nameCount,
                  data[(local + 30)..<(local + 30 + localNameCount)] == data[(position + 46)..<(position + 46 + nameCount)],
                  u16(position + 10) == 0 || u16(position + 10) == 8 else {
                throw AddonFailure("Имя или формат локальной записи ZIP не совпадает с оглавлением.")
            }
            if u16(position + 8) & 8 == 0 {
                guard u32(local + 14) == u32(position + 16), u32(local + 18) == u32(position + 20), u32(local + 22) == u32(position + 24) else {
                    throw AddonFailure("Контрольная сумма или размер локальной записи ZIP не совпадает с оглавлением.")
                }
            }
            let unixMode = (u32(position + 38) >> 16) & 0xf000
            guard unixMode == 0 || unixMode == 0x8000 || unixMode == 0x4000 else {
                throw AddonFailure("ZIP содержит ссылки или специальные файлы.")
            }
            try validateRelativePath(name)
            let normalized = name.precomposedStringWithCanonicalMapping.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard seen.insert(normalized).inserted else { throw AddonFailure("ZIP содержит повторяющиеся пути.") }
            expanded += Int64(u32(position + 24))
            guard expanded <= maximumBytes else { throw AddonFailure("Распакованный модуль превышает 128 МБ.") }
            paths.append(name); position = next
        }
        guard position == centralEnd else { throw AddonFailure("Лишние записи в оглавлении ZIP.") }
        return paths
    }

    static func validateRelativePath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              !components.contains(".."), !components.contains("."),
              !components.dropLast().contains("") else { throw AddonFailure("Небезопасный путь в ZIP-пакете.") }
    }

    static func info(at app: URL) -> [String: Any]? {
        guard app.pathExtension == "app", let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              value["CFBundleIdentifier"] as? String == bundleID else { return nil }
        return value
    }

    @discardableResult
    static func command(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(data: output, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else { throw AddonFailure(message.isEmpty ? "Не удалось проверить пакет." : String(message.prefix(1600))) }
        return message
    }

    static func validateApp(_ app: URL, expectedTeam: String? = nil) throws {
        guard let details = info(at: app), details["CFBundlePackageType"] as? String == "APPL",
              details["CFBundleExecutable"] as? String == "KomekHead",
              details["CFBundleShortVersionString"] is String,
              FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/KomekHead").path) else {
            throw AddonFailure("Выберите собранный Komek.AI Head Control.app или ZIP с ним. Архив исходников не является установочным пакетом.")
        }
        try validateTree(app)
        try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        if let team = expectedTeam {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { throw AddonFailure("Не удалось прочитать подпись приложения.") }
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
                  let signing = information as? [String: Any], signing[kSecCodeInfoTeamIdentifier as String] as? String == team else {
                throw AddonFailure("Подпись приложения не соответствует доверенному издателю.")
            }
            try command("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path])
        }
    }

    static func validateTree(_ root: URL) throws {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        let rootValues = try root.resourceValues(forKeys: Set(keys))
        guard rootValues.isSymbolicLink != true else { throw AddonFailure("Пакет не должен быть символической ссылкой.") }
        var enumerationError: Error?
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { _, error in enumerationError = error; return false }) else { throw AddonFailure("Не удалось прочитать пакет.") }
        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else { throw AddonFailure("Пакет содержит ссылки или специальные файлы.") }
            total += Int64(values.fileSize ?? 0)
            guard total <= maximumBytes else { throw AddonFailure("Размер дополнения превышает 128 МБ.") }
        }
        if let enumerationError { throw enumerationError }
    }

    static func preserveQuarantine(from source: URL, to destination: URL) throws {
        let key = "com.apple.quarantine"
        let count = getxattr(source.path, key, nil, 0, 0, 0)
        guard count > 0 else { return }
        var data = [UInt8](repeating: 0, count: count)
        guard getxattr(source.path, key, &data, data.count, 0, 0) == count,
              setxattr(destination.path, key, data, data.count, 0, 0) == 0 else {
            throw AddonFailure("Не удалось сохранить защитную метку macOS.")
        }
    }

    /// Resource forks in a ditto ZIP have names such as __MACOSX/._Komek.app.
    /// They are metadata files, not another application bundle.
    static func applicationBundle(in root: URL) throws -> URL {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        var enumerationError: Error?
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { _, error in
            enumerationError = error
            return false
        }) else { throw AddonFailure("Не удалось прочитать распакованный пакет.") }
        var apps: [URL] = []
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isSymbolicLink != true else { throw AddonFailure("Пакет содержит символическую ссылку.") }
            guard values.isDirectory == true else { continue }
            if url.lastPathComponent.caseInsensitiveCompare("__MACOSX") == .orderedSame {
                walker.skipDescendants()
            } else if url.pathExtension.lowercased() == "app" {
                apps.append(url)
                walker.skipDescendants()
            }
        }
        if let enumerationError { throw enumerationError }
        guard apps.count == 1 else { throw AddonFailure("Пакет должен содержать ровно одно приложение Komek.AI.") }
        return apps[0]
    }

    /// Check every existing ancestor before creating or renaming anything. macOS's
    /// root-owned /var and /tmp aliases are allowed; user-controlled links are not.
    static func validateInstallationDirectory(_ directory: URL) throws {
        guard directory.isFileURL else { throw AddonFailure("Папка установки должна находиться на этом Mac.") }
        let files = FileManager.default
        let components = directory.path.split(separator: "/")
        guard directory.path.hasPrefix("/"), !components.contains("."), !components.contains("..") else {
            throw AddonFailure("Некорректный путь к папке установки.")
        }
        var ancestors = ["/"]
        var prefix = ""
        for component in components {
            prefix += "/" + component
            ancestors.append(prefix)
        }
        // Do not resolve or standardize before checking: that could conceal a link.
        for path in ancestors {
            let attributes: [FileAttributeKey: Any]
            do { attributes = try files.attributesOfItem(atPath: path) }
            catch {
                let issue = error as NSError
                if issue.domain == NSCocoaErrorDomain,
                   issue.code == NSFileNoSuchFileError || issue.code == NSFileReadNoSuchFileError { continue }
                throw error
            }
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                let allowedTarget: String?
                switch path {
                case "/var": allowedTarget = "/private/var"
                case "/tmp": allowedTarget = "/private/tmp"
                default: allowedTarget = nil
                }
                let destination = try files.destinationOfSymbolicLink(atPath: path)
                guard let allowedTarget, destination == allowedTarget || "/" + destination == allowedTarget,
                      (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == 0 else {
                    throw AddonFailure("Папка установки и её родительские папки не должны быть символическими ссылками.")
                }
            } else if attributes[.type] as? FileAttributeType != .typeDirectory {
                throw AddonFailure("Папка установки должна быть обычной папкой.")
            }
        }
    }

    static func install(source: URL, directory: URL, expectedRelease: AddonRelease? = nil,
                        moveItem: ((URL, URL) throws -> Void)? = nil) throws -> URL {
        let files = FileManager.default
        try validateInstallationDirectory(directory)
        let installDirectory = directory.standardizedFileURL
        let move: (URL, URL) throws -> Void = moveItem ?? { source, destination in
            try files.moveItem(at: source, to: destination)
        }
        guard ["zip", "app"].contains(source.pathExtension.lowercased()) else { throw AddonFailure("Поддерживаются только .app и .zip.") }
        let sourceValues = try source.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey])
        guard sourceValues.isSymbolicLink != true else { throw AddonFailure("Выберите сам пакет, а не ссылку.") }
        if source.pathExtension.lowercased() == "app" { try validateTree(source) }
        else if Int64(sourceValues.fileSize ?? 0) > maximumBytes { throw AddonFailure("ZIP превышает 128 МБ.") }
        try validateInstallationDirectory(installDirectory)
        try files.createDirectory(at: installDirectory, withIntermediateDirectories: true)
        try validateInstallationDirectory(installDirectory)
        let directoryValues = try installDirectory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard directoryValues.isSymbolicLink != true, directoryValues.isDirectory == true else { throw AddonFailure("Папка установки должна быть обычной папкой.") }
        // Same filesystem: final commit is a rename, with rollback if replacing fails.
        let staging = installDirectory.appendingPathComponent(".install-" + UUID().uuidString)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var removeStaging = true
        defer { if removeStaging { try? files.removeItem(at: staging) } }
        let copied = staging.appendingPathComponent("package." + source.pathExtension.lowercased())
        try command("/usr/bin/ditto", ["--rsrc", "--extattr", source.path, copied.path])
        var candidate = copied
        if source.pathExtension.lowercased() == "zip" {
            let data = try Data(contentsOf: copied, options: .mappedIfSafe)
            guard data.count <= maximumBytes else { throw AddonFailure("ZIP превышает 128 МБ.") }
            if let release = expectedRelease {
                guard Int64(data.count) == release.byteCount,
                      SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == release.sha256.lowercased() else {
                    throw AddonFailure("Размер или SHA-256 загруженного пакета не совпадает с каталогом.")
                }
            }
            _ = try checkedArchivePaths(data)
            let extracted = staging.appendingPathComponent("expanded")
            try files.createDirectory(at: extracted, withIntermediateDirectories: false)
            try command("/usr/bin/ditto", ["-x", "-k", copied.path, extracted.path])
            try validateTree(extracted)
            candidate = try applicationBundle(in: extracted)
        } else if expectedRelease != nil { throw AddonFailure("Онлайн-каталог должен предоставлять ZIP-пакет.") }
        try validateApp(candidate, expectedTeam: expectedRelease?.teamIdentifier)
        if let expectedRelease, info(at: candidate)?["CFBundleShortVersionString"] as? String != expectedRelease.version {
            throw AddonFailure("Версия приложения не совпадает с каталогом.")
        }
        try preserveQuarantine(from: source, to: candidate)
        try validateInstallationDirectory(installDirectory)
        let destination = installDirectory.appendingPathComponent(appName)
        let backup = staging.appendingPathComponent("previous.app")
        let destinationValues = try? destination.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard destinationValues?.isSymbolicLink != true else { throw AddonFailure("Место установки занято символической ссылкой. Выберите обычную папку установки.") }
        let hadPrevious = files.fileExists(atPath: destination.path)
        if hadPrevious {
            guard destinationValues?.isDirectory == true, let existing = info(at: destination),
                  existing["CFBundleExecutable"] as? String == "KomekHead" else {
                throw AddonFailure("Место установки занято другим файлом или приложением. Оно сохранено; освободите это место вручную.")
            }
        }
        let destinationPath = destination.resolvingSymlinksInPath().standardizedFileURL.path
        let replacingRunningApplication = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { application in
            guard let bundle = application.bundleURL else { return false }
            return bundle.resolvingSymlinksInPath().standardizedFileURL.path == destinationPath
        }
        guard !replacingRunningApplication else {
            throw AddonFailure("Komek.AI был запущен во время установки. Остановите его и повторите.")
        }
        if hadPrevious { try move(destination, backup) }
        do { try move(candidate, destination) }
        catch {
            let installError = error
            if hadPrevious {
                do { try move(backup, destination) }
                catch {
                    removeStaging = false
                    throw AddonFailure("Не удалось завершить установку и восстановить прежнюю версию. Резервная копия сохранена: \(backup.path). Ошибка: \(installError.localizedDescription)")
                }
            }
            throw installError
        }
        return destination
    }
}
