import Foundation
import XCTest
@testable import Doppiko

final class FileAgentTests: XCTestCase {
    private var fixture: FileAgentFixture!

    override func setUpWithError() throws {
        fixture = try FileAgentFixture()
    }

    override func tearDownWithError() throws {
        // The fixture owns this unique temporary directory and nothing outside it.
        if let fixture { try FileManager.default.removeItem(at: fixture.base) }
        fixture = nil
    }

    func testSmallestFileRankingPrecedesPaginationAndSkipsFolders() async throws {
        let service = fixture.service()
        _ = await service.execute(.init(action: .create_folder, path: "folder"))
        for i in 0..<55 { try fixture.write("big-\(i)", in: .desktop, text: "abcd") }
        try fixture.write("z-small", in: .desktop, text: "x")
        let page = await service.execute(.init(action: .list, smallestFirst: true))
        XCTAssertEqual(page.entries.first?.name, "z-small")
        XCTAssertEqual(page.entries.first?.size, 1)
        XCTAssertEqual(page.totalCount, 56)
        XCTAssertFalse(page.entries.contains(where: \.isDirectory))
    }

    func testListAndCreateFolderUseOnlyTheRequestedRoot() async throws {
        try fixture.write("desktop-only.txt", in: .desktop, text: "desktop")
        try fixture.write("documents-only.txt", in: .documents, text: "documents")
        let service = fixture.service()
        let created = await service.execute(FileAgentRequest(action: .create_folder,
            location: .desktop, path: "Archive"))
        XCTAssertEqual(created.status, .completed)
        let listed = await service.execute(FileAgentRequest(action: .list, location: .desktop))
        XCTAssertEqual(listed.status, .completed)
        XCTAssertEqual(Set(listed.entries.map(\.name)), ["Archive", "desktop-only.txt"])
        let folder = try XCTUnwrap(listed.entries.first { $0.name == "Archive" })
        XCTAssertTrue(folder.isDirectory)
        XCTAssertFalse(folder.isSymbolicLink)
        XCTAssertEqual(folder.relativePath, "Archive")
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(listed.toolJSON.utf8)) as? [String: Any])
        XCTAssertFalse(fixture.exists("Archive", in: .documents))
    }

    func testListPaginationReachesEntriesAfterTwoHundredWithoutDuplicates() async throws {
        for index in 0..<225 {
            try fixture.write(String(format: "item-%03d.txt", index), in: .desktop, text: "fixture")
        }
        let service = fixture.service()
        let first = await service.execute(.init(action: .list, location: .desktop, offset: 0, limit: 200))
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(first.entries.count, 200)
        XCTAssertEqual(first.totalCount, 225)
        XCTAssertEqual(first.nextOffset, 200)
        let last = await service.execute(.init(action: .list, location: .desktop, offset: first.nextOffset ?? 0, limit: 200))
        XCTAssertEqual(last.entries.count, 25)
        XCTAssertNil(last.nextOffset)
        XCTAssertEqual(Set((first.entries + last.entries).map(\.name)).count, 225)
        let expected = fixture.root(.desktop).resolvingSymlinksInPath().standardizedFileURL
        let actual = await service.rootURL(for: .desktop)
        XCTAssertEqual(actual, expected)
    }

    func testOmittedDestinationLocationKeepsDownloadsMovesInsideDownloads() async throws {
        try fixture.write("report.txt", in: .downloads, text: "download fixture")
        let direct = FileAgentRequest(action: .move, location: .downloads, paths: ["report.txt"],
                                      destinationFolder: "Archive", createDestinationFolder: true)
        XCTAssertEqual(direct.destinationLocation, .downloads)
        let decoded = try FileAgentRequest(arguments: ["action": "move", "location": "downloads",
            "paths": ["report.txt"], "destinationFolder": "Archive", "createDestinationFolder": true])
        XCTAssertEqual(decoded.destinationLocation, .downloads)
        let result = await fixture.service().execute(decoded)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(try fixture.readText("Archive/report.txt", in: .downloads), "download fixture")
        XCTAssertFalse(fixture.exists("report.txt", in: .downloads))
        XCTAssertFalse(fixture.exists("Archive", in: .desktop))
    }

    func testMissingRootReportsTheLocationThatNeedsAccess() async {
        let service = FileAgentService(roots: [.desktop: fixture.root(.desktop)], journalURL: fixture.journal)
        let result = await service.execute(FileAgentRequest(action: .list, location: .downloads))
        XCTAssertEqual(result.status, .needsFolderAccess)
        XCTAssertEqual(result.accessLocation, .downloads)
        XCTAssertTrue(result.entries.isEmpty)
    }

    func testFilesDirectoriesAndSymlinkMoveAndUndoAfterServiceReload() async throws {
        let original = Data("  Original — café\n\tСәлем  ".utf8)
        try original.write(to: fixture.url("note.txt", in: .desktop))
        try fixture.write("bundle/nested/child.txt", in: .desktop, text: "nested data")
        let target = fixture.external.appendingPathComponent("target.txt")
        try Data("external target is unchanged".utf8).write(to: target)
        let link = fixture.url("shortcut", in: .desktop)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let service = fixture.service()

        let listed = await service.execute(FileAgentRequest(action: .list, location: .desktop))
        XCTAssertTrue(try XCTUnwrap(listed.entries.first { $0.name == "shortcut" }).isSymbolicLink)
        let moved = await service.execute(FileAgentRequest(action: .move, location: .desktop,
            paths: ["note.txt", "bundle", "shortcut"], destinationLocation: .documents,
            destinationFolder: "Sorted", createDestinationFolder: true))
        XCTAssertEqual(moved.status, .completed)
        XCTAssertEqual(moved.moves.count, 3)
        let transactionID = try XCTUnwrap(moved.transactionID)
        XCTAssertFalse(fixture.exists("note.txt", in: .desktop))
        XCTAssertFalse(fixture.exists("bundle", in: .desktop))
        XCTAssertFalse(fixture.exists("shortcut", in: .desktop))
        XCTAssertEqual(try fixture.read("Sorted/note.txt", in: .documents), original)
        XCTAssertEqual(try fixture.readText("Sorted/bundle/nested/child.txt", in: .documents), "nested data")
        XCTAssertTrue(fixture.isSymlink("Sorted/shortcut", in: .documents))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(
            atPath: fixture.url("Sorted/shortcut", in: .documents).path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), Data("external target is unchanged".utf8))
        XCTAssertFalse(try Data(contentsOf: fixture.journal).isEmpty)

        // A new service must recover the persisted transaction, not rely on actor memory.
        let reloaded = fixture.service()
        let undone = await reloaded.execute(FileAgentRequest(action: .undo_move, transactionID: transactionID))
        XCTAssertEqual(undone.status, .completed)
        XCTAssertEqual(try fixture.read("note.txt", in: .desktop), original)
        XCTAssertEqual(try fixture.readText("bundle/nested/child.txt", in: .desktop), "nested data")
        XCTAssertTrue(fixture.isSymlink("shortcut", in: .desktop))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), Data("external target is unchanged".utf8))
        for path in ["Sorted/note.txt", "Sorted/bundle", "Sorted/shortcut"] {
            XCTAssertFalse(fixture.exists(path, in: .documents))
        }
    }

    func testCollisionPreflightsTheEntireBatchWithoutMovingAnything() async throws {
        try fixture.write("first.txt", in: .desktop, text: "first source")
        try fixture.write("second.txt", in: .desktop, text: "second source")
        try fixture.write("Inbox/second.txt", in: .downloads, text: "existing destination")
        let result = await fixture.service().execute(FileAgentRequest(action: .move,
            paths: ["first.txt", "second.txt"], destinationLocation: .downloads, destinationFolder: "Inbox"))
        XCTAssertEqual(result.status, .conflict)
        XCTAssertEqual(try fixture.readText("first.txt", in: .desktop), "first source")
        XCTAssertEqual(try fixture.readText("second.txt", in: .desktop), "second source")
        XCTAssertEqual(try fixture.readText("Inbox/second.txt", in: .downloads), "existing destination")
        XCTAssertFalse(fixture.exists("Inbox/first.txt", in: .downloads))
    }

    func testMissingDestinationDoesNotCreateAFolderUnlessRequested() async throws {
        try fixture.write("keep.txt", in: .desktop, text: "keep")
        let result = await fixture.service().execute(FileAgentRequest(action: .move,
            paths: ["keep.txt"], destinationLocation: .workspace,
            destinationFolder: "Missing", createDestinationFolder: false))
        XCTAssertNotEqual(result.status, .completed)
        XCTAssertEqual(try fixture.readText("keep.txt", in: .desktop), "keep")
        XCTAssertFalse(fixture.exists("Missing", in: .workspace))
    }

    func testAbsoluteTraversalAndRootSourcesAreRejectedWithoutChanges() async throws {
        try fixture.write("keep.txt", in: .desktop, text: "keep")
        let external = fixture.external.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: external)
        let service = fixture.service()
        for source in [external.path, "../external/outside.txt", "folder/../../external/outside.txt", ".", ""] {
            let result = await service.execute(FileAgentRequest(action: .move,
                paths: [source], destinationLocation: .documents))
            XCTAssertNotEqual(result.status, .completed, "Rejected source: \(source)")
            XCTAssertEqual(try fixture.readText("keep.txt", in: .desktop), "keep")
            XCTAssertEqual(try Data(contentsOf: external), Data("outside".utf8))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root(.documents).path), [])
        }
    }

    func testSymlinkParentCannotEscapeTheSourceRoot() async throws {
        let external = fixture.external.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: fixture.url("portal", in: .desktop),
                                                 withDestinationURL: fixture.external)
        let result = await fixture.service().execute(FileAgentRequest(action: .move,
            paths: ["portal/outside.txt"], destinationLocation: .documents))
        XCTAssertNotEqual(result.status, .completed)
        XCTAssertTrue(fixture.isSymlink("portal", in: .desktop))
        XCTAssertEqual(try Data(contentsOf: external), Data("outside".utf8))
        XCTAssertFalse(fixture.exists("outside.txt", in: .documents))
    }

    func testListAndDestinationCannotFollowASymlinkOutsideTheirRoot() async throws {
        try fixture.write("keep.txt", in: .desktop, text: "keep")
        let external = fixture.external.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: fixture.url("portal", in: .documents),
                                                 withDestinationURL: fixture.external)
        let service = fixture.service()
        let listed = await service.execute(FileAgentRequest(action: .list, location: .documents, path: "portal"))
        XCTAssertNotEqual(listed.status, .completed)
        XCTAssertTrue(listed.entries.isEmpty)
        let moved = await service.execute(FileAgentRequest(action: .move,
            paths: ["keep.txt"], destinationLocation: .documents, destinationFolder: "portal"))
        XCTAssertNotEqual(moved.status, .completed)
        XCTAssertEqual(try fixture.readText("keep.txt", in: .desktop), "keep")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.external.appendingPathComponent("keep.txt").path))
        XCTAssertEqual(try Data(contentsOf: external), Data("outside".utf8))
    }

    func testTraversalAndAbsoluteDestinationsAreRejectedWithoutCreatingFolders() async throws {
        try fixture.write("keep.txt", in: .desktop, text: "keep")
        let service = fixture.service()
        for destination in ["../external/new-folder", fixture.external.appendingPathComponent("new-folder").path] {
            let result = await service.execute(FileAgentRequest(action: .move,
                paths: ["keep.txt"], destinationLocation: .documents,
                destinationFolder: destination, createDestinationFolder: true))
            XCTAssertNotEqual(result.status, .completed)
            XCTAssertEqual(try fixture.readText("keep.txt", in: .desktop), "keep")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.external.appendingPathComponent("new-folder").path))
        }
    }

    func testDuplicateAndNestedSourcesAreRejectedAsAWholeBatch() async throws {
        try fixture.write("folder/child.txt", in: .desktop, text: "child")
        let service = fixture.service()
        for sources in [["folder/child.txt", "folder/child.txt"], ["folder", "folder/child.txt"]] {
            let result = await service.execute(FileAgentRequest(action: .move,
                paths: sources, destinationLocation: .downloads))
            XCTAssertNotEqual(result.status, .completed)
            XCTAssertEqual(try fixture.readText("folder/child.txt", in: .desktop), "child")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root(.downloads).path), [])
        }
    }

    func testMoveIntoTheSourceDirectoryAndMoveOntoItselfAreRejected() async throws {
        try fixture.write("folder/child.txt", in: .desktop, text: "child")
        let service = fixture.service()
        let descendant = await service.execute(FileAgentRequest(action: .move,
            paths: ["folder"], destinationFolder: "folder/nested", createDestinationFolder: true))
        XCTAssertNotEqual(descendant.status, .completed)
        XCTAssertFalse(fixture.exists("folder/nested", in: .desktop))
        let samePath = await service.execute(FileAgentRequest(action: .move, paths: ["folder/child.txt"],
            destinationFolder: "folder"))
        XCTAssertNotEqual(samePath.status, .completed)
        XCTAssertEqual(try fixture.readText("folder/child.txt", in: .desktop), "child")
    }

    func testUndoRefusesAnEditedFileAndLeavesTheEntireBatchAtDestination() async throws {
        try fixture.write("first.txt", in: .desktop, text: "alpha")
        try fixture.write("second.txt", in: .desktop, text: "bravo")
        let service = fixture.service()
        let moved = await service.execute(FileAgentRequest(action: .move,
            paths: ["first.txt", "second.txt"], destinationLocation: .documents))
        XCTAssertEqual(moved.status, .completed)
        let transaction = try XCTUnwrap(moved.transactionID)
        try fixture.write("second.txt", in: .documents, text: "omega")
        try fixture.advanceModificationDate("second.txt", in: .documents)
        let undone = await service.execute(FileAgentRequest(action: .undo_move, transactionID: transaction))
        XCTAssertEqual(undone.status, .conflict)
        XCTAssertFalse(fixture.exists("first.txt", in: .desktop))
        XCTAssertFalse(fixture.exists("second.txt", in: .desktop))
        XCTAssertEqual(try fixture.readText("first.txt", in: .documents), "alpha")
        XCTAssertEqual(try fixture.readText("second.txt", in: .documents), "omega")
    }

    func testUndoChecksDescendantMetadataEvenWhenDirectoryMetadataIsRestored() async throws {
        try fixture.write("folder/nested/child.txt", in: .desktop, text: "alpha")
        let service = fixture.service()
        let moved = await service.execute(FileAgentRequest(action: .move,
            paths: ["folder"], destinationLocation: .downloads))
        XCTAssertEqual(moved.status, .completed)
        let transaction = try XCTUnwrap(moved.transactionID)
        let directory = fixture.url("folder", in: .downloads)
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        try fixture.write("folder/nested/child.txt", in: .downloads, text: "omega")
        try fixture.advanceModificationDate("folder/nested/child.txt", in: .downloads)
        if let modified = attributes[.modificationDate] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: directory.path)
        }
        let undone = await service.execute(FileAgentRequest(action: .undo_move, transactionID: transaction))
        XCTAssertEqual(undone.status, .conflict)
        XCTAssertFalse(fixture.exists("folder", in: .desktop))
        XCTAssertEqual(try fixture.readText("folder/nested/child.txt", in: .downloads), "omega")
    }

    func testUndoRefusesAReplacementEvenWithTheSameContentsAndModificationDate() async throws {
        try fixture.write("original.txt", in: .desktop, text: "same bytes")
        let service = fixture.service()
        let moved = await service.execute(FileAgentRequest(action: .move,
            paths: ["original.txt"], destinationLocation: .documents))
        XCTAssertEqual(moved.status, .completed)
        let transaction = try XCTUnwrap(moved.transactionID)
        let destination = fixture.url("original.txt", in: .documents)
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let replacement = fixture.url("replacement.txt", in: .documents)
        try Data("same bytes".utf8).write(to: replacement)
        if let modified = attributes[.modificationDate] {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: replacement.path)
        }
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: replacement, to: destination)
        let undone = await service.execute(FileAgentRequest(action: .undo_move, transactionID: transaction))
        XCTAssertEqual(undone.status, .conflict)
        XCTAssertFalse(fixture.exists("original.txt", in: .desktop))
        XCTAssertEqual(try fixture.readText("original.txt", in: .documents), "same bytes")
    }

    func testUndoNeverOverwritesAnOccupiedOriginalPath() async throws {
        try fixture.write("original.txt", in: .desktop, text: "moved original")
        let service = fixture.service()
        let moved = await service.execute(FileAgentRequest(action: .move,
            paths: ["original.txt"], destinationLocation: .documents))
        XCTAssertEqual(moved.status, .completed)
        let transaction = try XCTUnwrap(moved.transactionID)
        try fixture.write("original.txt", in: .desktop, text: "new occupant")
        let undone = await service.execute(FileAgentRequest(action: .undo_move, transactionID: transaction))
        XCTAssertEqual(undone.status, .conflict)
        XCTAssertEqual(try fixture.readText("original.txt", in: .desktop), "new occupant")
        XCTAssertEqual(try fixture.readText("original.txt", in: .documents), "moved original")
    }

    func testSecondMoveFailureRollsBackTheFirstAndJournalPrecedesMutation() async throws {
        try fixture.write("first.txt", in: .desktop, text: "first")
        try fixture.write("second.txt", in: .desktop, text: "second")
        let operation = FileAgentFailSecondMove(journal: fixture.journal)
        let service = FileAgentService(roots: fixture.roots, journalURL: fixture.journal,
            moveOperation: { source, destination in try operation.move(source, destination) })
        let result = await service.execute(FileAgentRequest(action: .move,
            paths: ["first.txt", "second.txt"], destinationLocation: .workspace))
        XCTAssertNotEqual(result.status, .completed)
        XCTAssertTrue(operation.journalExistedBeforeFirstMove)
        XCTAssertEqual(operation.calls, 2)
        XCTAssertEqual(try fixture.readText("first.txt", in: .desktop), "first")
        XCTAssertEqual(try fixture.readText("second.txt", in: .desktop), "second")
        XCTAssertFalse(fixture.exists("first.txt", in: .workspace))
        XCTAssertFalse(fixture.exists("second.txt", in: .workspace))
    }
}

private final class FileAgentFixture {
    let base: URL
    let roots: [FileAgentLocation: URL]
    let journal: URL
    let external: URL

    init() throws {
        let temporaryBase = FileManager.default.temporaryDirectory.appendingPathComponent("Doppiko-FileAgentTests-\(UUID().uuidString)", isDirectory: true)
        base = temporaryBase
        roots = Dictionary(uniqueKeysWithValues: FileAgentLocation.allCases.map {
            ($0, temporaryBase.appendingPathComponent($0.rawValue, isDirectory: true))
        })
        journal = base.appendingPathComponent("state/transactions.json")
        external = base.appendingPathComponent("external", isDirectory: true)
        do {
            for directory in Array(roots.values) + [external, journal.deletingLastPathComponent()] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        } catch {
            try? FileManager.default.removeItem(at: base)
            throw error
        }
    }

    func root(_ location: FileAgentLocation) -> URL { roots[location]! }
    func url(_ path: String, in location: FileAgentLocation) -> URL { root(location).appendingPathComponent(path) }
    func service() -> FileAgentService { FileAgentService(roots: roots, journalURL: journal) }
    func exists(_ path: String, in location: FileAgentLocation) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url(path, in: location).path)) != nil
    }
    func isSymlink(_ path: String, in location: FileAgentLocation) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url(path, in: location).path)
        return attributes?[.type] as? FileAttributeType == .typeSymbolicLink
    }
    func write(_ path: String, in location: FileAgentLocation, text: String) throws {
        let target = url(path, in: location)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: target)
    }
    func read(_ path: String, in location: FileAgentLocation) throws -> Data { try Data(contentsOf: url(path, in: location)) }
    func readText(_ path: String, in location: FileAgentLocation) throws -> String {
        String(decoding: try read(path, in: location), as: UTF8.self)
    }
    func advanceModificationDate(_ path: String, in location: FileAgentLocation) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                             ofItemAtPath: url(path, in: location).path)
    }
}

private final class FileAgentFailSecondMove: @unchecked Sendable {
    private let lock = NSLock()
    private let journal: URL
    private var callCount = 0
    private var journalSeen = false

    init(journal: URL) { self.journal = journal }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return callCount }
    var journalExistedBeforeFirstMove: Bool { lock.lock(); defer { lock.unlock() }; return journalSeen }

    func move(_ source: URL, _ destination: URL) throws {
        lock.lock()
        callCount += 1
        let index = callCount
        if index == 1 {
            journalSeen = (try? Data(contentsOf: journal)).map { !$0.isEmpty } == true
        }
        lock.unlock()
        if index == 2 { throw NSError(domain: "FileAgentTests.InjectedMove", code: 2) }
        try FileManager.default.moveItem(at: source, to: destination)
    }
}
