import Foundation
import XCTest
@testable import Doppiko

final class LocalKeywordInstallationTests: XCTestCase {
    func testRedirectsNeverDowngradeOrCarryCredentials() throws {
        XCTAssertTrue(LocalKeywordInstallationPolicy.acceptsRedirect(try XCTUnwrap(URL(string: "https://cdn.example.org/model.bin"))))
        for raw in ["http://cdn.example.org/model.bin", "file:///tmp/model.bin", "https://user:secret@example.org/model.bin"] {
            XCTAssertFalse(LocalKeywordInstallationPolicy.acceptsRedirect(try XCTUnwrap(URL(string: raw))))
        }
    }
    func testTransferEnforcesPinnedByteCeilingAndExpectedSize() {
        let size = Int64(LocalKeywordResources.modelBytes)
        XCTAssertTrue(LocalKeywordInstallationPolicy.acceptsTransfer(bytes: 1, expected: size))
        XCTAssertTrue(LocalKeywordInstallationPolicy.acceptsTransfer(bytes: size, expected: -1))
        XCTAssertFalse(LocalKeywordInstallationPolicy.acceptsTransfer(bytes: size + 1, expected: -1))
        XCTAssertFalse(LocalKeywordInstallationPolicy.acceptsTransfer(bytes: 1, expected: size + 1))
        XCTAssertFalse(LocalKeywordInstallationPolicy.acceptsTransfer(bytes: -1, expected: size))
    }
    @MainActor
    func testCorruptCachedModelIsNotOverwrittenOrSilentlyAccepted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko.KeywordIntegrity.\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = directory.appendingPathComponent("model.bin")
        let original = Data([1, 2, 3, 4])
        try original.write(to: model)
        let resources = LocalKeywordResources(helperURL: URL(fileURLWithPath: "/usr/bin/true"), modelURL: model)
        do {
            try await resources.ensureModel { _ in }
            XCTFail("An unrelated four-byte file cannot pass a pinned32MB model check")
        } catch is CancellationError { XCTFail("This fixture is not cancelled") }
        catch { XCTAssertEqual(try Data(contentsOf: model), original) }
    }
}
