import Foundation

/// Offline file-agent exercise. Every root and journal belongs to one disposable
/// fixture; stdout contains only check metadata, never paths or file contents.
enum FileAgentSmoke {
    static func run() async -> Int32 {
        var checks: [String: Bool] = [
            "fixtureReady": false, "listScoped": false, "toolJSONValid": false,
            "folderCreated": false, "batchMoved": false, "directoryPreserved": false,
            "symlinkPreserved": false, "symlinkTargetUnchanged": false,
            "journalPersisted": false, "undoAfterReload": false,
            "collisionUnchanged": false, "containmentRejected": false,
            "modifiedUndoRefused": false, "partialMoveRolledBack": false,
            "journalBeforeMutation": false, "fixtureRemoved": false
        ]
        var fixture: Fixture?
        var stage = "setup"
        var errorCode: Int?
        do {
            let temporary = try Fixture()
            fixture = temporary
            checks["fixtureReady"] = true
            var service = temporary.service()
            let original = Data("  Temporary fixture — café\n".utf8)
            let targetData = Data("temporary external link target".utf8)
            try original.write(to: temporary.url("note.txt", in: .desktop))
            try temporary.write("bundle/nested/child.txt", in: .desktop, data: Data("nested fixture".utf8))
            let target = temporary.external.appendingPathComponent("target.txt")
            try targetData.write(to: target)
            try FileManager.default.createSymbolicLink(at: temporary.url("shortcut", in: .desktop),
                                                     withDestinationURL: target)

            stage = "list"
            let listed = await service.execute(FileAgentRequest(action: .list, location: .desktop))
            checks["listScoped"] = listed.status == .completed
                && Set(listed.entries.map(\.name)) == ["note.txt", "bundle", "shortcut"]
                && listed.entries.first { $0.name == "shortcut" }?.isSymbolicLink == true
            checks["toolJSONValid"] = (try? JSONSerialization.jsonObject(with: Data(listed.toolJSON.utf8))) is [String: Any]
            try require(checks["listScoped"] == true && checks["toolJSONValid"] == true)

            stage = "create_folder"
            let created = await service.execute(FileAgentRequest(action: .create_folder,
                location: .documents, path: "Archive"))
            checks["folderCreated"] = created.status == .completed && temporary.exists("Archive", in: .documents)
            try require(checks["folderCreated"] == true)

            stage = "move"
            let moved = await service.execute(FileAgentRequest(action: .move,
                paths: ["note.txt", "bundle", "shortcut"], destinationLocation: .documents,
                destinationFolder: "Archive"))
            checks["batchMoved"] = moved.status == .completed && moved.moves.count == 3
                && !temporary.exists("note.txt", in: .desktop)
                && !temporary.exists("bundle", in: .desktop)
                && !temporary.exists("shortcut", in: .desktop)
                && (try? temporary.read("Archive/note.txt", in: .documents)) == original
            checks["directoryPreserved"] = (try? temporary.read("Archive/bundle/nested/child.txt", in: .documents)) == Data("nested fixture".utf8)
            checks["symlinkPreserved"] = temporary.isSymlink("Archive/shortcut", in: .documents)
                && (try? FileManager.default.destinationOfSymbolicLink(
                    atPath: temporary.url("Archive/shortcut", in: .documents).path)) == target.path
            checks["symlinkTargetUnchanged"] = (try? Data(contentsOf: target)) == targetData
            checks["journalPersisted"] = (try? Data(contentsOf: temporary.journal)).map { !$0.isEmpty } == true
            try require(["batchMoved", "directoryPreserved", "symlinkPreserved", "symlinkTargetUnchanged", "journalPersisted"]
                .allSatisfy { checks[$0] == true })
            guard let transactionID = moved.transactionID else { throw CheckFailure.check }

            stage = "undo"
            let reloaded = temporary.service()
            let undone = await reloaded.execute(FileAgentRequest(action: .undo_move, transactionID: transactionID))
            service = reloaded
            checks["undoAfterReload"] = undone.status == .completed
                && (try? temporary.read("note.txt", in: .desktop)) == original
                && (try? temporary.read("bundle/nested/child.txt", in: .desktop)) == Data("nested fixture".utf8)
                && temporary.isSymlink("shortcut", in: .desktop)
                && !temporary.exists("Archive/note.txt", in: .documents)
                && !temporary.exists("Archive/bundle", in: .documents)
                && !temporary.exists("Archive/shortcut", in: .documents)
                && (try? Data(contentsOf: target)) == targetData
            try require(checks["undoAfterReload"] == true)

            stage = "collision"
            let existing = Data("existing destination fixture".utf8)
            try temporary.write("note.txt", in: .downloads, data: existing)
            let collision = await service.execute(FileAgentRequest(action: .move,
                paths: ["bundle", "note.txt"], destinationLocation: .downloads))
            checks["collisionUnchanged"] = collision.status == .conflict
                && (try? temporary.read("note.txt", in: .desktop)) == original
                && (try? temporary.read("bundle/nested/child.txt", in: .desktop)) == Data("nested fixture".utf8)
                && (try? temporary.read("note.txt", in: .downloads)) == existing
                && !temporary.exists("bundle", in: .downloads)
            try require(checks["collisionUnchanged"] == true)

            stage = "containment"
            let escaped = await service.execute(FileAgentRequest(action: .move,
                paths: ["../external/target.txt"], destinationLocation: .workspace))
            checks["containmentRejected"] = escaped.status != .completed
                && (try? Data(contentsOf: target)) == targetData
                && !temporary.exists("target.txt", in: .workspace)
            try require(checks["containmentRejected"] == true)

            stage = "undo_guard"
            let guardMove = await service.execute(FileAgentRequest(action: .move,
                paths: ["note.txt"], destinationLocation: .workspace))
            guard guardMove.status == .completed, let guardTransaction = guardMove.transactionID else {
                throw CheckFailure.check
            }
            let edited = Data("edited temporary fixture".utf8)
            try temporary.write("note.txt", in: .workspace, data: edited)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                ofItemAtPath: temporary.url("note.txt", in: .workspace).path)
            let refused = await service.execute(FileAgentRequest(action: .undo_move, transactionID: guardTransaction))
            checks["modifiedUndoRefused"] = refused.status == .conflict
                && !temporary.exists("note.txt", in: .desktop)
                && (try? temporary.read("note.txt", in: .workspace)) == edited
            try require(checks["modifiedUndoRefused"] == true)

            stage = "rollback"
            try temporary.write("rollback-a.txt", in: .desktop, data: Data("a".utf8))
            try temporary.write("rollback-b.txt", in: .desktop, data: Data("b".utf8))
            let rollbackJournal = temporary.journal.deletingLastPathComponent().appendingPathComponent("rollback.json")
            let fault = FileAgentSmokeMoveFault(journal: rollbackJournal)
            let rollbackService = FileAgentService(roots: temporary.roots, journalURL: rollbackJournal,
                moveOperation: { source, destination in try fault.move(source, destination) })
            let failed = await rollbackService.execute(FileAgentRequest(action: .move,
                paths: ["rollback-a.txt", "rollback-b.txt"], destinationLocation: .downloads))
            checks["partialMoveRolledBack"] = failed.status != .completed && fault.calls == 2
                && (try? temporary.read("rollback-a.txt", in: .desktop)) == Data("a".utf8)
                && (try? temporary.read("rollback-b.txt", in: .desktop)) == Data("b".utf8)
                && !temporary.exists("rollback-a.txt", in: .downloads)
                && !temporary.exists("rollback-b.txt", in: .downloads)
            checks["journalBeforeMutation"] = fault.journalBeforeFirstMove
        } catch {
            // Numeric error codes and fixed stage names cannot disclose user data.
            errorCode = (error as NSError).code
        }

        if let fixture {
            do {
                try FileManager.default.removeItem(at: fixture.base)
                checks["fixtureRemoved"] = !FileManager.default.fileExists(atPath: fixture.base.path)
            } catch {
                stage = "cleanup"
                errorCode = (error as NSError).code
            }
        }
        let passed = checks.values.allSatisfy { $0 }
        var metadata: [String: Any] = ["passed": passed, "checks": checks,
            "temporaryRootsOnly": true, "rootCount": FileAgentLocation.allCases.count]
        if !passed { metadata["stage"] = stage }
        if let errorCode { metadata["errorCode"] = errorCode }
        if let data = try? JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) { print("FILE_AGENT_CHECK " + json) }
        return passed ? 0 : 1
    }

    private enum CheckFailure: Error { case check }
    private static func require(_ condition: Bool) throws {
        if !condition { throw CheckFailure.check }
    }

    private struct Fixture {
        let base: URL
        let roots: [FileAgentLocation: URL]
        let journal: URL
        let external: URL

        init() throws {
            let temporaryBase = FileManager.default.temporaryDirectory.appendingPathComponent(
                "Doppiko-FileAgentSmoke-\(UUID().uuidString)", isDirectory: true)
            base = temporaryBase
            roots = Dictionary(uniqueKeysWithValues: FileAgentLocation.allCases.map {
                ($0, temporaryBase.appendingPathComponent($0.rawValue, isDirectory: true))
            })
            journal = temporaryBase.appendingPathComponent("state/transactions.json")
            external = temporaryBase.appendingPathComponent("external", isDirectory: true)
            do {
                for directory in Array(roots.values) + [external, journal.deletingLastPathComponent()] {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                }
            } catch {
                try? FileManager.default.removeItem(at: temporaryBase)
                throw error
            }
        }

        func url(_ path: String, in location: FileAgentLocation) -> URL { roots[location]!.appendingPathComponent(path) }
        func service() -> FileAgentService { FileAgentService(roots: roots, journalURL: journal) }
        func exists(_ path: String, in location: FileAgentLocation) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: url(path, in: location).path)) != nil
        }
        func isSymlink(_ path: String, in location: FileAgentLocation) -> Bool {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url(path, in: location).path)
            return attributes?[.type] as? FileAttributeType == .typeSymbolicLink
        }
        func write(_ path: String, in location: FileAgentLocation, data: Data) throws {
            let target = url(path, in: location)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
        }
        func read(_ path: String, in location: FileAgentLocation) throws -> Data { try Data(contentsOf: url(path, in: location)) }
    }
}

private final class FileAgentSmokeMoveFault: @unchecked Sendable {
    private let lock = NSLock()
    private let journal: URL
    private var count = 0
    private var sawJournal = false
    init(journal: URL) { self.journal = journal }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    var journalBeforeFirstMove: Bool { lock.lock(); defer { lock.unlock() }; return sawJournal }

    func move(_ source: URL, _ destination: URL) throws {
        lock.lock()
        count += 1
        let index = count
        if index == 1 { sawJournal = (try? Data(contentsOf: journal)).map { !$0.isEmpty } == true }
        lock.unlock()
        if index == 2 { throw NSError(domain: "FileAgentSmoke.InjectedMove", code: 2) }
        try FileManager.default.moveItem(at: source, to: destination)
    }
}
