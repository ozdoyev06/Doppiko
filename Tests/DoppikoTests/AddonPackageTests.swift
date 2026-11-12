import Darwin
import Foundation
import XCTest
@testable import Doppiko

final class AddonPackageTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-addon-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Minimal stored-file ZIP, including a real local record for security consistency checks.
    private func zip(name: String = "Komek.app/Contents/Info.plist", localName: String? = nil, mode: UInt32 = 0x81a40000, expanded: UInt32 = 0) -> Data {
        var data = Data()
        func u16(_ value: UInt16) { data.append(UInt8(value & 255)); data.append(UInt8(value >> 8)) }
        func u32(_ value: UInt32) { u16(UInt16(value & 65535)); u16(UInt16(value >> 16)) }
        let local = Data((localName ?? name).utf8), central = Data(name.utf8)
        u32(0x04034b50); u16(20); u16(0); u16(0); u16(0); u16(0); u32(0); u32(0); u32(expanded)
        u16(UInt16(local.count)); u16(0); data.append(local)
        let offset = data.count
        u32(0x02014b50); u16(0x0314); u16(20); u16(0); u16(0); u16(0); u16(0); u32(0); u32(0); u32(expanded)
        u16(UInt16(central.count)); u16(0); u16(0); u16(0); u16(0); u32(mode); u32(0); data.append(central)
        let size = data.count - offset
        u32(0x06054b50); u16(0); u16(0); u16(1); u16(1); u32(UInt32(size)); u32(UInt32(offset)); u16(0)
        return data
    }

    func testZIPAcceptsSafeRegularFile() throws {
        XCTAssertEqual(try AddonPackage.checkedArchivePaths(zip()), ["Komek.app/Contents/Info.plist"])
    }

    func testZIPRejectsTraversalAndAbsolutePaths() {
        for name in ["../escape", "/tmp/escape", "Komek.app/../escape", "Komek.app\\escape", "Komek.app//file", "Komek.app/./file", "C:/escape", "a\nb"] {
            XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(zip(name: name)), name)
        }
    }

    func testZIPRejectsLocalFilenameMismatch() {
        XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(zip(localName: "../../escape")))
    }

    func testZIPRejectsSymlinksAndOversizedExpansion() {
        XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(zip(mode: 0xa1ff0000)))
        XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(zip(expanded: UInt32(AddonPackage.maximumBytes + 1))))
    }

    func testZIPRejectsTruncationAndMissingDirectory() {
        XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(Data()))
        XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(zip().dropLast()))
        XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(Data(repeating: 0, count: 200)))
    }

    func testZIPRejectsExcessiveEntryCountBeforeExtraction() {
        var archive = zip()
        let end = archive.count - 22
        let count = UInt16(AddonPackage.maximumArchiveEntries + 1)
        for offset in [8, 10] {
            archive[end + offset] = UInt8(count & 255)
            archive[end + offset + 1] = UInt8(count >> 8)
        }
        XCTAssertThrowsError(try AddonPackage.checkedArchivePaths(archive)) { error in
            XCTAssertTrue(error.localizedDescription.contains("4096"))
        }
    }

    func testApplicationSelectionIgnoresAppleDoubleAndRegularAppNamedFiles() throws {
        let root = try temporary()
        let app = root.appendingPathComponent("Komek.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let metadata = root.appendingPathComponent("__MACOSX")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data("AppleDouble metadata".utf8).write(to: metadata.appendingPathComponent("._Komek.app"))
        try FileManager.default.createDirectory(at: metadata.appendingPathComponent("Not-an-application.app"), withIntermediateDirectories: true)
        try Data("ordinary file".utf8).write(to: root.appendingPathComponent("Readme.app"))
        XCTAssertEqual(try AddonPackage.applicationBundle(in: root).resolvingSymlinksInPath().path,
                       app.resolvingSymlinksInPath().path)
    }

    func testApplicationSelectionRejectsAmbiguousApplications() throws {
        let root = try temporary()
        for name in ["First.app", "Second.app"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        XCTAssertThrowsError(try AddonPackage.applicationBundle(in: root))
    }

    func testCatalogRequiresHTTPSDigestAndPublisher() throws {
        let valid = AddonRelease(id: AddonPackage.bundleID, version: "1.0", downloadURL: URL(string: "https://downloads.example.test/Komek.zip")!, sha256: String(repeating: "a", count: 64), byteCount: 100, teamIdentifier: "ABCDEFGHIJ")
        XCTAssertNoThrow(try valid.validate(expectedTeam: "ABCDEFGHIJ"))
        XCTAssertThrowsError(try valid.validate(expectedTeam: "DIFFERENT1"))
        let insecure = AddonRelease(id: valid.id, version: valid.version, downloadURL: URL(string: "http://downloads.example.test/Komek.zip")!, sha256: valid.sha256, byteCount: valid.byteCount, teamIdentifier: valid.teamIdentifier)
        XCTAssertThrowsError(try insecure.validate(expectedTeam: valid.teamIdentifier))
    }

    func testRejectsSourceArchiveWithoutInstalling() throws {
        let root = try temporary(), source = root.appendingPathComponent("source.zip"), destination = root.appendingPathComponent("Applications")
        try zip(name: "Sources/KomekHead.swift").write(to: source)
        XCTAssertThrowsError(try AddonPackage.install(source: source, directory: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent(AddonPackage.appName).path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    private func signedApp(root: URL, version: String) throws -> URL {
        let app = root.appendingPathComponent("Input-" + UUID().uuidString + ".app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": AddonPackage.bundleID, "CFBundleExecutable": "KomekHead", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version, "CFBundleVersion": "1"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: contents.appendingPathComponent("MacOS/KomekHead"))
        try AddonPackage.command("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    func testSignedLocalAppInstallsUpdatesAndPreservesPriorOnFailure() throws {
        let root = try temporary(), directory = root.appendingPathComponent("Applications")
        let original = try signedApp(root: root, version: "1.0")
        let installed = try AddonPackage.install(source: original, directory: directory)
        XCTAssertEqual(AddonPackage.info(at: installed)?["CFBundleShortVersionString"] as? String, "1.0")
        let update = try signedApp(root: root, version: "1.1")
        _ = try AddonPackage.install(source: update, directory: directory)
        XCTAssertEqual(AddonPackage.info(at: installed)?["CFBundleShortVersionString"] as? String, "1.1")
        // Corrupt the signed executable; the verified installation must remain intact.
        let executable = update.appendingPathComponent("Contents/MacOS/KomekHead")
        let handle = try FileHandle(forWritingTo: executable); try handle.seekToEnd(); try handle.write(contentsOf: Data("tampered".utf8)); try handle.close()
        XCTAssertThrowsError(try AddonPackage.install(source: update, directory: directory))
        XCTAssertEqual(AddonPackage.info(at: installed)?["CFBundleShortVersionString"] as? String, "1.1")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [AddonPackage.appName])
    }

    func testFailedFinalRenameRestoresPreviousVersion() throws {
        let root = try temporary(), directory = root.appendingPathComponent("Applications")
        let original = try signedApp(root: root, version: "1.0")
        let installed = try AddonPackage.install(source: original, directory: directory)
        let update = try signedApp(root: root, version: "1.1")
        var moves: [String] = []
        XCTAssertThrowsError(try AddonPackage.install(source: update, directory: directory, moveItem: { source, destination in
            moves.append(source.lastPathComponent)
            if source.lastPathComponent == "package.app", destination.path == installed.path {
                throw AddonFailure("Simulated final rename failure")
            }
            try FileManager.default.moveItem(at: source, to: destination)
        }))
        XCTAssertEqual(moves, [AddonPackage.appName, "package.app", "previous.app"])
        XCTAssertEqual(AddonPackage.info(at: installed)?["CFBundleShortVersionString"] as? String, "1.0")
        try AddonPackage.validateApp(installed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [AddonPackage.appName])
    }

    func testQuarantineIsPreservedForSelectedLocalPackage() throws {
        let root = try temporary(), app = try signedApp(root: root, version: "1.0")
        let quarantine = Data("0081;00000000;DoppikoPackageTests;".utf8)
        let result = quarantine.withUnsafeBytes { bytes in
            setxattr(app.path, "com.apple.quarantine", bytes.baseAddress, bytes.count, 0, 0)
        }
        XCTAssertEqual(result, 0)
        let installed = try AddonPackage.install(source: app, directory: root.appendingPathComponent("Applications"))
        let count = getxattr(installed.path, "com.apple.quarantine", nil, 0, 0, 0)
        XCTAssertEqual(count, quarantine.count)
        guard count > 0 else { return }
        var installedValue = Data(count: count)
        let read = installedValue.withUnsafeMutableBytes { bytes in
            getxattr(installed.path, "com.apple.quarantine", bytes.baseAddress, bytes.count, 0, 0)
        }
        XCTAssertEqual(read, count)
        XCTAssertEqual(installedValue, quarantine)
    }

    func testDirectorySymlinkIsRejectedBeforeCopy() throws {
        let root = try temporary(), app = try signedApp(root: root, version: "1.0")
        try FileManager.default.createSymbolicLink(at: app.appendingPathComponent("Contents/escape"), withDestinationURL: URL(fileURLWithPath: "/tmp"))
        XCTAssertThrowsError(try AddonPackage.install(source: app, directory: root.appendingPathComponent("Applications")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Applications").path))
    }

    func testSelectedArchiveSymlinkIsRejected() throws {
        let root = try temporary(), archive = root.appendingPathComponent("Source.zip")
        try zip().write(to: archive)
        let link = root.appendingPathComponent("Selected.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
        let destination = root.appendingPathComponent("Applications")
        XCTAssertThrowsError(try AddonPackage.install(source: link, directory: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testInstallationRejectsSymlinkParentBeforeCreatingDirectories() throws {
        let root = try temporary(), app = try signedApp(root: root, version: "1.0")
        let actual = root.appendingPathComponent("Actual")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("Applications")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: actual)
        let nested = link.appendingPathComponent("Doppiko Add-ons")
        XCTAssertThrowsError(try AddonPackage.install(source: app, directory: nested))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: actual.path), [])
        XCTAssertThrowsError(try AddonPackage.install(source: app, directory: link))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: actual.path), [])
    }
    func testRealKomekPackageWhenProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["DOPPIKO_ADDON_TEST_APP"] else {
            throw XCTSkip("Set DOPPIKO_ADDON_TEST_APP to a built Komek.AI Head Control.app for release-package smoke testing.")
        }
        let root = try temporary(), app = URL(fileURLWithPath: path), directory = root.appendingPathComponent("Installed")
        try AddonPackage.validateApp(app)
        let installed = try AddonPackage.install(source: app, directory: directory)
        let expected = AddonPackage.info(at: app)?["CFBundleShortVersionString"] as? String
        XCTAssertEqual(AddonPackage.info(at: installed)?["CFBundleShortVersionString"] as? String, expected)
        let archive = root.appendingPathComponent("Komek.zip")
        try AddonPackage.command("/usr/bin/ditto", ["-c", "-k", "--keepParent", "--sequesterRsrc", app.path, archive.path])
        _ = try AddonPackage.install(source: archive, directory: directory)
        try AddonPackage.validateApp(installed)
        XCTAssertEqual(AddonPackage.info(at: installed)?["CFBundleShortVersionString"] as? String, expected)
        let tampered = root.appendingPathComponent("Tampered.app")
        try AddonPackage.command("/usr/bin/ditto", [app.path, tampered.path])
        let executable = tampered.appendingPathComponent("Contents/MacOS/KomekHead")
        let handle = try FileHandle(forWritingTo: executable)
        try handle.seekToEnd(); try handle.write(contentsOf: Data("corrupted".utf8)); try handle.close()
        XCTAssertThrowsError(try AddonPackage.install(source: tampered, directory: directory))
        try AddonPackage.validateApp(installed)
    }

    func testUnrelatedDestinationIsNeverReplaced() throws {
        let root = try temporary(), app = try signedApp(root: root, version: "1.0"), directory = root.appendingPathComponent("Applications")
        let unrelated = directory.appendingPathComponent(AddonPackage.appName)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        let marker = unrelated.appendingPathComponent("Keep-me.txt")
        try Data("unrelated application".utf8).write(to: marker)
        XCTAssertThrowsError(try AddonPackage.install(source: app, directory: directory))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "unrelated application")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [AddonPackage.appName])
    }

}
