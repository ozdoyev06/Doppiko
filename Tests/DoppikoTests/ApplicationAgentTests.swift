import Foundation
import XCTest
@testable import Doppiko

final class ApplicationAgentTests: XCTestCase {
    private let motorBundle = "app.zanderrroff.motorcoast.mac"
    private func app(_ name: String, _ bundle: String, path: String? = nil, pid: Int32? = nil) -> ApplicationCandidate {
        ApplicationCandidate(name: name, bundleID: bundle,
            url: URL(fileURLWithPath: path ?? "/Applications/\(name).app"), processID: pid)
    }
    private func receipt(_ app: ApplicationCandidate, pid: Int32 = 42) -> ApplicationLaunchReceipt {
        ApplicationLaunchReceipt(name: app.name, bundleID: app.bundleID, url: app.url, processID: pid)
    }
    private func json(_ value: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }

    @MainActor
    func testNormalizedDisplayNameLaunchReturnsActualNativeIdentityExactlyOnce() async throws {
        let installed = app("Orbit Painter", "test.orbit.painter")
        var queries: [String] = [], launches: [ApplicationCandidate] = []
        let agent = ApplicationAgent(catalog: { query in queries.append(query); return [installed] }, launcher: { selected in
            launches.append(selected); return self.receipt(selected, pid: 714)
        })
        let report = try await agent.execute(["action": "launch", "query": "  ORBIT - painter.app  "])
        let result = try json(report)
        XCTAssertEqual(queries, ["ORBIT - painter.app"])
        XCTAssertEqual(launches, [installed])
        XCTAssertEqual(result["status"] as? String, "launched")
        XCTAssertEqual(result["succeeded"] as? Bool, true)
        XCTAssertEqual(result["requiresObservation"] as? Bool, true)
        XCTAssertEqual(result["taskComplete"] as? Bool, false)
        let identity = try XCTUnwrap(result["application"] as? [String: Any])
        XCTAssertEqual(identity["bundleID"] as? String, installed.bundleID)
        XCTAssertEqual(identity["processID"] as? Int, 714)
    }

    @MainActor
    func testExactBundleIDAndExistingSystemAliasesUseOnlyInstalledMetadata() async throws {
        let cases = [("калькулятор", "com.apple.calculator"), ("Calculator", "com.apple.calculator"),
                     ("сафари", "com.apple.Safari"), ("Safari", "com.apple.Safari"),
                     ("заметки", "com.apple.Notes"), ("Notes", "com.apple.Notes"),
                     ("TextEdit", "com.apple.TextEdit"), ("Finder", "com.apple.finder"),
                     ("COM.APPLE.SAFARI", "com.apple.Safari")]
        for (query, bundle) in cases {
            let installed = app("Localized application", bundle)
            var launches = 0
            let agent = ApplicationAgent(catalog: { _ in [installed] }, launcher: { selected in
                launches += 1; return self.receipt(selected)
            })
            _ = try await agent.launch(query)
            XCTAssertEqual(launches, 1, query)
        }
    }

    @MainActor
    func testMotorCoastAliasRequiresTheActuallyInstalledKnownBundle() async throws {
        let installed = app("MotorCoast", motorBundle)
        for query in ["Motor Coast", "MotorQuast", "MotorQuest", "Мотор Квест", "Мотор Кваст", "Мотор Коаст"] {
            var selected: ApplicationCandidate?
            let agent = ApplicationAgent(catalog: { _ in [installed] }, launcher: { app in
                selected = app; return self.receipt(app)
            })
            _ = try await agent.launch(query)
            XCTAssertEqual(selected, installed)
        }
        var launches = 0
        let wrong = app("Motor Coast", "com.example.motorquast.mac")
        let agent = ApplicationAgent(catalog: { _ in [wrong] }, launcher: { selected in
            launches += 1; return self.receipt(selected)
        })
        do { _ = try await agent.launch("Motor Coast"); XCTFail("An alias must not invent or substitute the installed identity") }
        catch ApplicationAgentError.notFound { }
        XCTAssertEqual(launches, 0)
    }

    @MainActor
    func testLiteralMotorQuestTitleTakesPrecedenceOverTheSpeechVariant() async throws {
        let literal = app("MotorQuest", "test.motorquest")
        let coast = app("Motor Coast", motorBundle)
        let agent = ApplicationAgent(catalog: { _ in [coast, literal] }, launcher: { selected in
            XCTAssertEqual(selected, literal)
            return self.receipt(selected)
        })
        _ = try await agent.launch("MotorQuest")
    }

    @MainActor
    func testInventedBundleFailureReportsFactualCandidatesWithoutLaunching() async throws {
        let installed = app("MotorCoast", motorBundle, pid: 99)
        var launches = 0
        let agent = ApplicationAgent(catalog: { _ in [installed] }, launcher: { selected in
            launches += 1; return self.receipt(selected)
        })
        do { _ = try await agent.launch("com.example.motorquast.mac"); XCTFail("A nonexistent identifier must not launch an inferred app") }
        catch ApplicationAgentError.notFound(let report) {
            let result = try json(report)
            XCTAssertEqual(result["status"] as? String, "not_found")
            XCTAssertEqual(result["exactMatchCount"] as? Int, 0)
            let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
            XCTAssertEqual(candidates.map { $0["bundleID"] as? String }, [motorBundle])
            XCTAssertEqual(candidates.first?["processID"] as? Int, 99)
        }
        XCTAssertEqual(launches, 0)
    }

    @MainActor
    func testAmbiguousExactNamesReturnBothActualCandidatesWithoutOpeningEither() async throws {
        let first = app("Sketch Pad", "test.first", path: "/Applications/Sketch Pad.app")
        let second = app("Sketch-Pad", "test.second", path: "/Users/fixture/Applications/Sketch Pad.app")
        var launches = 0
        let agent = ApplicationAgent(catalog: { _ in [first, second] }, launcher: { selected in
            launches += 1; return self.receipt(selected)
        })
        do { _ = try await agent.launch("sketch pad"); XCTFail("Ambiguous exact matches need a choice") }
        catch ApplicationAgentError.ambiguous(let report) {
            let result = try json(report)
            XCTAssertEqual(result["exactMatchCount"] as? Int, 2)
            let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
            XCTAssertEqual(Set(candidates.compactMap { $0["bundleID"] as? String }), ["test.first", "test.second"])
        }
        XCTAssertEqual(launches, 0)
    }

    @MainActor
    func testSearchIsReadOnlyBoundedAndPartialNameNeverAuthorizesLaunch() async throws {
        let installed = (0..<12).map { app("Painter \($0)", "test.painter.\($0)") }
        var launches = 0
        let agent = ApplicationAgent(catalog: { _ in installed }, launcher: { selected in
            launches += 1; return self.receipt(selected)
        })
        let report = try await agent.execute(["action": "search", "query": "Painter"])
        let result = try json(report)
        XCTAssertEqual((result["candidates"] as? [[String: Any]])?.count, 8)
        XCTAssertEqual(result["truncated"] as? Bool, true)
        XCTAssertEqual(result["exactMatchCount"] as? Int, 0)
        do { _ = try await agent.launch("Painter"); XCTFail("A partial match must not launch") }
        catch ApplicationAgentError.notFound { }
        XCTAssertEqual(launches, 0)
    }

    @MainActor
    func testRepeatedCatalogSourcesForOneURLDoNotCreateFalseAmbiguityAndKeepRunningPID() async throws {
        let installed = app("Orbit", "test.orbit"), running = app("Orbit", "test.orbit", pid: 77)
        var launches = 0
        let agent = ApplicationAgent(catalog: { _ in [installed, running, installed] }, launcher: { selected in
            launches += 1; XCTAssertEqual(selected.processID, 77); return self.receipt(selected, pid: 77)
        })
        _ = try await agent.launch("Orbit")
        XCTAssertEqual(launches, 1)
    }

    @MainActor
    func testInvalidArgumentsPathsAndURLsAreRejectedBeforeCatalogOrLaunch() async throws {
        var lookups = 0, launches = 0
        let agent = ApplicationAgent(catalog: { _ in lookups += 1; return [] }, launcher: { selected in
            launches += 1; return self.receipt(selected)
        })
        for query in ["", "   ", "/bin/sh", "../Other.app", "https://example.com/App.app", "file:///Applications/App.app", "App\\Other", "App\nOther"] {
            do { _ = try await agent.launch(query); XCTFail("Invalid query: \(query)") }
            catch ApplicationAgentError.invalidArguments { }
        }
        let invalidArguments: [[String: Any]] = [["action": "delete", "query": "Orbit"],
                                               ["action": "search", "query": "Orbit", "url": "/bin/sh"]]
        for arguments in invalidArguments {
            do { _ = try await agent.execute(arguments); XCTFail("Invalid schema must remain local") }
            catch ApplicationAgentError.invalidArguments { }
        }
        XCTAssertEqual(lookups, 0)
        XCTAssertEqual(launches, 0)
    }

    @MainActor
    func testStopCheckAfterDiscoveryPreventsDispatchAndWrongReceiptCannotClaimSuccess() async throws {
        let installed = app("Orbit", "test.orbit")
        var launches = 0
        let agent = ApplicationAgent(catalog: { _ in [installed] }, launcher: { selected in
            launches += 1
            return ApplicationLaunchReceipt(name: "Different app", bundleID: "test.wrong", url: selected.url, processID: 42)
        })
        do { _ = try await agent.launch("Orbit", beforeLaunch: { throw DesktopError.stopped }); XCTFail("Stop must prevent launch") }
        catch DesktopError.stopped { }
        XCTAssertEqual(launches, 0)
        do { _ = try await agent.launch("Orbit"); XCTFail("A mismatched native receipt cannot confirm success") }
        catch ApplicationAgentError.launchUnverified(let report) {
            XCTAssertEqual(try json(report)["status"] as? String, "launch_unverified")
        }
        XCTAssertEqual(launches, 1)
    }

    func testNativeCatalogReadsPrivateBundlesWithoutEnteringAppsHiddenBackupsOrBuildTrees() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko.ApplicationCatalog.\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func bundle(_ relative: String, _ identifier: String) throws -> URL {
            let url = root.appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleName": identifier,
                                        "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Contents/Info.plist"))
            return url
        }
        _ = try bundle("Visible.app", "test.visible")
        _ = try bundle("Utilities/Tool.app", "test.utility")
        _ = try bundle("Utilities/Utilities/Deep.app", "test.deep")
        _ = try bundle("Utilities/Utilities/Utilities/TooDeep.app", "test.toodeep")
        _ = try bundle(".Hidden.app", "test.hidden")
        _ = try bundle("Backups/Old.app", "test.backup")
        _ = try bundle("Doppiko Builds/Old.app", "test.build")
        _ = try bundle("Visible.app/Contents/Applications/Embedded.app", "test.embedded")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Linked.app"),
                                                   withDestinationURL: root.appendingPathComponent("Visible.app"))
        let found = try ApplicationAgent.discoverApplications(in: [root])
        XCTAssertEqual(Set(found.map(\.bundleID)), ["test.visible", "test.utility", "test.deep"])
    }
}
