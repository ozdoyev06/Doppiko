import CryptoKit
import Darwin
import Foundation

/// All file IO runs on this actor, never on the UI actor. Only relative paths
/// within fixed logical roots reach FileManager. No shell or Trash operation.
actor FileAgentService {
    typealias MoveOperation = @Sendable (URL, URL) throws -> Void
    private let manager = FileManager()
    private let roots: [FileAgentLocation: URL]
    private let journalURL: URL
    private let moveOperation: MoveOperation
    private var loaded = false
    private var journal = MoveJournal()
    private static let maximumJournalBytes = 4 * 1024 * 1024

    init(roots: [FileAgentLocation: URL]? = nil, journalURL: URL? = nil, moveOperation: MoveOperation? = nil) {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Doppiko")
        self.roots = roots ?? [
            .desktop: fm.urls(for: .desktopDirectory, in: .userDomainMask)[0],
            .documents: fm.urls(for: .documentDirectory, in: .userDomainMask)[0],
            .downloads: fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0],
            .workspace: support.appendingPathComponent("Workspace", isDirectory: true)
        ]
        self.journalURL = journalURL ?? support.appendingPathComponent("FileAgent/moves-v1.json")
        self.moveOperation = moveOperation ?? { try FileManager.default.moveItem(at: $0, to: $1) }
    }

    /// Expected canonical root for the UI's folder-grant panel. This never
    /// rebinds a logical location or accepts a path supplied by the model.
    func rootURL(for location: FileAgentLocation) -> URL? {
        roots[location]?.resolvingSymlinksInPath().standardizedFileURL
    }

    func execute(_ request: FileAgentRequest) -> FileAgentResult {
        do {
            try Task.checkCancellation()
            switch request.action {
            case .list: return try list(request)
            case .create_folder: return try createFolder(request)
            case .move: return try move(request)
            case .undo_move: return try undo(request)
            }
        } catch let failure as Failure {
            return .init(action: request.action, status: failure.status, message: failure.message,
                         accessLocation: failure.location)
        } catch is CancellationError {
            return .init(action: request.action, status: .failed, message: "File operation cancelled before completion. Inspect its move transaction before repeating.")
        } catch {
            return .init(action: request.action, status: .failed, message: "The file operation could not complete: " + error.localizedDescription)
        }
    }

    private func list(_ request: FileAgentRequest) throws -> FileAgentResult {
        guard request.offset >= 0, (50...200).contains(request.limit) else {
            throw Failure.invalid("List offset must be nonnegative and page size between 50 and 200.")
        }
        let folder = try folderURL(request.location, request.path)
        let items = try io(request.location) { try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) }
        var entries: [FileAgentEntry] = []
        for item in items {
            guard let identity = try io(request.location, { try Self.identity(item) }) else { continue }
            if request.smallestFirst && identity.kind != UInt32(S_IFREG) { continue }
            let prefix = try relative(request.path, allowRoot: true)
            entries.append(.init(name: item.lastPathComponent,
                relativePath: prefix.isEmpty ? item.lastPathComponent : prefix + "/" + item.lastPathComponent,
                isDirectory: identity.kind == UInt32(S_IFDIR), isSymbolicLink: identity.kind == UInt32(S_IFLNK), size: identity.size))
        }
        entries.sort {
            if request.smallestFirst, $0.size != $1.size { return $0.size < $1.size }
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let start = min(request.offset, entries.count)
        let proposedEnd = start + min(request.limit, entries.count - start)
        var page: [FileAgentEntry] = []
        var pageBytes = 2
        let encoder = JSONEncoder()
        for entry in entries[start..<proposedEnd] {
            let bytes = try encoder.encode(entry).count + 1
            if !page.isEmpty, pageBytes + bytes > 24_000 { break }
            page.append(entry); pageBytes += bytes
        }
        let end = start + page.count
        return .init(action: .list, status: .completed,
            message: end < entries.count ? "Folder page listed. Use nextOffset to continue; no files changed." : "Folder contents listed. No files changed.",
            entries: page, totalCount: entries.count,
            nextOffset: end < entries.count ? end : nil)
    }

    private func createFolder(_ request: FileAgentRequest) throws -> FileAgentResult {
        let normalized = try relative(request.path, allowRoot: false)
        let url = try entryURL(request.location, normalized)
        if let existing = try io(request.location, { try Self.identity(url) }) {
            guard existing.kind == UInt32(S_IFDIR) else { throw Failure.conflict("That path already exists and is not a new folder.") }
            _ = try folderURL(request.location, normalized)
            return .init(action: .create_folder, status: .completed, message: "The folder already exists. No files changed.")
        }
        try io(request.location) { try manager.createDirectory(at: url, withIntermediateDirectories: true) }
        _ = try folderURL(request.location, normalized)
        return .init(action: .create_folder, status: .completed, message: "Folder created. No files were moved or deleted.")
    }

    private func move(_ request: FileAgentRequest) throws -> FileAgentResult {
        try loadJournal()
        guard !request.paths.isEmpty, request.paths.count <= 100 else { throw Failure.invalid("Choose between 1 and 100 exact source paths per move.") }
        let names = try request.paths.map { try relative($0, allowRoot: false) }
        guard Set(names).count == names.count else { throw Failure.conflict("The source list contains the same path more than once.") }
        let destinationName = try relative(request.destinationFolder, allowRoot: true)
        let destination = try destinationFolder(request.destinationLocation, destinationName, mayCreate: request.createDestinationFolder)
        var plans: [MovePlan] = []
        for name in names {
            let source = try entryURL(request.location, name)
            let fingerprint = try io(request.location) { try self.fingerprint(source) }
            let destinationRelative = destinationName.isEmpty ? source.lastPathComponent : destinationName + "/" + source.lastPathComponent
            let target = destination.appendingPathComponent(source.lastPathComponent)
            guard source.path != target.path else { throw Failure.conflict("A source is already in that destination folder.") }
            guard !(fingerprint.identity.kind == UInt32(S_IFDIR) && Self.contains(destination, in: source)) else {
                throw Failure.conflict("A folder cannot be moved into itself or one of its descendants.")
            }
            guard try io(request.destinationLocation, { try Self.identity(target) }) == nil else {
                throw Failure.conflict("Destination already contains “" + source.lastPathComponent + "”. Nothing was moved or overwritten.")
            }
            plans.append(.init(sourceLocation: request.location, sourceRelative: name, sourcePath: source.path,
                destinationLocation: request.destinationLocation, destinationRelative: destinationRelative, destinationPath: target.path,
                before: fingerprint))
        }
        for i in plans.indices {
            for j in plans.indices where j > i {
                let a = URL(fileURLWithPath: plans[i].sourcePath), b = URL(fileURLWithPath: plans[j].sourcePath)
                guard Self.pathKey(a) != Self.pathKey(b), !Self.contains(a, in: b), !Self.contains(b, in: a) else {
                    throw Failure.conflict("Choose either a folder or its contents, not overlapping source paths.")
                }
                guard Self.pathKey(URL(fileURLWithPath: plans[i].destinationPath)) != Self.pathKey(URL(fileURLWithPath: plans[j].destinationPath)) else { throw Failure.conflict("Two source entries have the same destination name.") }
            }
        }
        let transaction = MoveTransaction(id: UUID().uuidString, createdAt: Date(), kind: "move", state: "pending", plans: plans)
        return try apply(transaction, action: .move, createDestination: request.createDestinationFolder ? destination : nil,
                         destinationLocation: request.destinationLocation)
    }

    private func undo(_ request: FileAgentRequest) throws -> FileAgentResult {
        try loadJournal()
        let original: MoveTransaction?
        if let id = request.transactionID { original = journal.transactions.first { $0.id == id && $0.kind == "move" } }
        else { original = journal.transactions.last { $0.kind == "move" && $0.state == "completed" } }
        guard let original else { throw Failure.conflict("No completed move was found to undo.") }
        guard original.state == "completed" else { throw Failure.conflict("This move is already undone or was interrupted. No files were changed; inspect its recorded paths.") }
        var inverse: [MovePlan] = []
        for plan in original.plans.reversed() {
            try validateRecordedPaths(plan)
            let source = URL(fileURLWithPath: plan.sourcePath), destination = URL(fileURLWithPath: plan.destinationPath)
            guard let expected = plan.after, try io(plan.destinationLocation, { try fingerprint(destination) }) == expected else {
                throw Failure.conflict("A moved entry changed or was replaced. Undo refused so newer work is preserved.")
            }
            guard try io(plan.sourceLocation, { try Self.identity(source) }) == nil else { throw Failure.conflict("An original path is occupied. Undo never overwrites it.") }
            _ = try folderURL(plan.sourceLocation, sourceParentRelative(plan.sourceRelative))
            inverse.append(.init(sourceLocation: plan.destinationLocation, sourceRelative: plan.destinationRelative, sourcePath: plan.destinationPath,
                destinationLocation: plan.sourceLocation, destinationRelative: plan.sourceRelative, destinationPath: plan.sourcePath, before: expected))
        }
        let transaction = MoveTransaction(id: UUID().uuidString, createdAt: Date(), kind: "undo", state: "pending", plans: inverse)
        var result = try apply(transaction, action: .undo_move, createDestination: nil, destinationLocation: request.location)
        if result.status == .completed {
            if let index = journal.transactions.firstIndex(where: { $0.id == original.id }) { journal.transactions[index].state = "undone" }
            do { try persistJournal() }
            catch { result.status = .partialFailure; result.message = "Files were restored, but the final history update failed. Do not repeat the undo; inspect the restored paths." }
            result.transactionID = original.id
        }
        return result
    }

    private func apply(_ initial: MoveTransaction, action: FileAgentAction, createDestination: URL?,
                       destinationLocation: FileAgentLocation) throws -> FileAgentResult {
        var transaction = initial
        try Task.checkCancellation()
        journal.transactions.append(transaction)
        do { try persistJournal() } // Mandatory durable record BEFORE the first move.
        catch { journal.transactions.removeAll { $0.id == transaction.id }; throw error }
        var completed: [Int] = []
        var uncertain = false
        do {
            try Task.checkCancellation()
            if let folder = createDestination {
                try io(destinationLocation) { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
            }
            for index in transaction.plans.indices {
                try Task.checkCancellation()
                let plan = transaction.plans[index]
                try validateRecordedPaths(plan)
                let source = URL(fileURLWithPath: plan.sourcePath), target = URL(fileURLWithPath: plan.destinationPath)
                guard try io(plan.sourceLocation, { try fingerprint(source) }) == plan.before else { throw Failure.conflict("A source changed during preflight. Remaining moves were stopped.") }
                guard try io(plan.destinationLocation, { try Self.identity(target) }) == nil else { throw Failure.conflict("A destination appeared during the move. Nothing was overwritten.") }
                do { try io(plan.destinationLocation) { try moveOperation(source, target) } }
                catch {
                    let sourceExists = (try? Self.identity(source)) != nil
                    if !sourceExists {
                        uncertain = true
                        // Same-volume identity proves an operation that threw
                        // nevertheless moved the original entry. Never guess
                        // ownership of a newly created/copied external entry.
                        if let actual = try? fingerprint(target), actual.identity.sameEntry(as: plan.before.identity) {
                            transaction.plans[index].after = actual
                            completed.append(index)
                            uncertain = false
                        }
                    }
                    throw error
                }
                let after: Fingerprint
                do { after = try io(plan.destinationLocation) { try fingerprint(target) } }
                catch { uncertain = true; throw error }
                transaction.plans[index].after = after
                completed.append(index)
                guard try io(plan.sourceLocation, { try Self.identity(source) }) == nil,
                      after.identity.kind == plan.before.identity.kind,
                      (after.identity.kind == UInt32(S_IFDIR) || after.identity.size == plan.before.identity.size) else {
                    throw Failure.invalid("Move verification failed. Inspect the recorded paths before repeating.")
                }
                update(transaction); try persistJournal()
            }
            transaction.state = "completed"
            update(transaction); try persistJournal()
            return .init(action: action, status: .completed,
                message: action == .undo_move ? "Moved entries restored. No files were overwritten or deleted." : "Entries moved into the destination folder. Nothing was trashed or overwritten.",
                moves: transaction.plans.map { $0.result(didMove: true) }, transactionID: transaction.id)
        } catch {
            let originalError = error
            var unrolled: [Int] = []
            for index in completed.reversed() {
                let plan = transaction.plans[index]
                do {
                    try validateRecordedPaths(plan)
                    let source = URL(fileURLWithPath: plan.sourcePath), target = URL(fileURLWithPath: plan.destinationPath)
                    guard let expected = plan.after, try fingerprint(target) == expected,
                          try Self.identity(source) == nil else { unrolled.append(index); continue }
                    try manager.moveItem(at: target, to: source)
                    guard try Self.identity(target) == nil, try Self.identity(source) != nil else { unrolled.append(index); continue }
                    transaction.plans[index].after = nil
                } catch { unrolled.append(index) }
            }
            transaction.state = unrolled.isEmpty && !uncertain ? "rolled_back" : "partial"
            update(transaction)
            let saved = (try? persistJournal()) != nil
            let partial = !unrolled.isEmpty || uncertain
            let failure = originalError as? Failure
            let prefix = partial ? "Some moves could not be safely restored; inspect the recorded source and destination paths. Do not repeat the batch. "
                : "The batch stopped; completed moves were restored. No files were deleted or overwritten. A newly created destination folder may remain. "
            return .init(action: action, status: partial ? .partialFailure : (failure?.status ?? .failed),
                message: prefix + (failure?.message ?? originalError.localizedDescription) + (saved ? "" : " The recovery-history update also failed."),
                moves: transaction.plans.map { $0.result(didMove: $0.after != nil) }, transactionID: transaction.id,
                accessLocation: failure?.location)
        }
    }

    // Entry containment resolves the PARENT only. Resolving the whole source
    // would move a symlink's target, including applications outside Desktop.
    private func entryURL(_ location: FileAgentLocation, _ path: String) throws -> URL {
        let name = try relative(path, allowRoot: false)
        let root = try rootURL(location)
        let proposed = root.appendingPathComponent(name).standardizedFileURL
        let parent = proposed.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard Self.contains(parent, in: root) else { throw Failure.invalid("A parent symbolic link leaves the selected location.") }
        return parent.appendingPathComponent(proposed.lastPathComponent)
    }
    private func folderURL(_ location: FileAgentLocation, _ path: String) throws -> URL {
        let name = try relative(path, allowRoot: true)
        let root = try rootURL(location)
        let folder: URL
        if name.isEmpty { folder = root }
        else { folder = try entryURL(location, name).resolvingSymlinksInPath().standardizedFileURL }
        guard Self.contains(folder, in: root) else { throw Failure.invalid("The folder resolves outside the selected location.") }
        guard let identity = try io(location, { try Self.identity(folder) }), identity.kind == UInt32(S_IFDIR) else { throw Failure.invalid("The requested folder does not exist.") }
        return folder
    }
    private func destinationFolder(_ location: FileAgentLocation, _ path: String, mayCreate: Bool) throws -> URL {
        if path.isEmpty { return try rootURL(location) }
        let url = try entryURL(location, path)
        if try io(location, { try Self.identity(url) }) != nil { return try folderURL(location, path) }
        guard mayCreate else { throw Failure.invalid("The destination folder does not exist. Create it or set createDestinationFolder=true.") }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard Self.contains(resolved, in: try rootURL(location)) else { throw Failure.invalid("Destination is outside the selected location.") }
        return resolved
    }
    private func rootURL(_ location: FileAgentLocation) throws -> URL {
        guard let configured = roots[location] else { throw Failure.access(location) }
        let root = configured.resolvingSymlinksInPath().standardizedFileURL
        if location == .workspace, try io(location, { try Self.identity(root) }) == nil {
            try io(location) { try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        }
        guard let identity = try io(location, { try Self.identity(root) }), identity.kind == UInt32(S_IFDIR) else { throw Failure.invalid("That file location does not exist.") }
        return root
    }
    private func relative(_ path: String, allowRoot: Bool) throws -> String {
        guard path.utf8.count <= 4096, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.utf8.contains(0) else { throw Failure.invalid("Use a relative path inside the selected location.") }
        if path.isEmpty, allowRoot { return "" }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw Failure.invalid("Empty components and parent traversal are not allowed.") }
        return parts.joined(separator: "/")
    }
    private func sourceParentRelative(_ path: String) -> String {
        path.split(separator: "/").dropLast().joined(separator: "/")
    }
    private static func pathKey(_ url: URL) -> String {
        let value = url.path.precomposedStringWithCanonicalMapping
        var ancestor = url.deletingLastPathComponent()
        for _ in 0..<64 {
            if let properties = try? ancestor.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
               let sensitive = properties.volumeSupportsCaseSensitiveNames {
                return sensitive ? value : value.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            }
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            ancestor = parent
        }
        return value
    }
    private static func contains(_ child: URL, in parent: URL) -> Bool {
        let childPath = pathKey(child), parentPath = pathKey(parent)
        return childPath == parentPath || childPath.hasPrefix(parentPath.hasSuffix("/") ? parentPath : parentPath + "/")
    }
    private func validateRecordedPaths(_ plan: MovePlan) throws {
        guard try entryURL(plan.sourceLocation, plan.sourceRelative).path == plan.sourcePath,
              try entryURL(plan.destinationLocation, plan.destinationRelative).path == plan.destinationPath else {
            throw Failure.conflict("A parent folder or symbolic link changed. Recorded paths were not followed.")
        }
    }

    private static func identity(_ url: URL) throws -> Identity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return .init(device: Int64(info.st_dev), inode: UInt64(info.st_ino), kind: UInt32(info.st_mode) & UInt32(S_IFMT),
            mode: UInt32(info.st_mode), size: info.st_size, modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
            modifiedNanos: Int64(info.st_mtimespec.tv_nsec), changedSeconds: Int64(info.st_ctimespec.tv_sec),
            changedNanos: Int64(info.st_ctimespec.tv_nsec))
    }
    private func fingerprint(_ url: URL) throws -> Fingerprint {
        guard let identity = try Self.identity(url) else { throw Failure.conflict("A source or moved entry no longer exists.") }
        var hash = SHA256()
        var count = 0
        func visit(_ directory: URL, prefix: String) throws {
            let children = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                try Task.checkCancellation()
                count += 1
                guard let value = try Self.identity(child) else { throw Failure.conflict("Folder contents changed during verification.") }
                let name = prefix + child.lastPathComponent
                hash.update(data: Data((name + "\u{0}" + value.signature + "\n").utf8))
                if value.kind == UInt32(S_IFDIR) { try visit(child, prefix: name + "/") }
            }
        }
        if identity.kind == UInt32(S_IFDIR) { try visit(url, prefix: "") }
        return .init(identity: identity, treeSignature: hash.finalize().map { String(format: "%02x", $0) }.joined(), descendants: count)
    }
    private func io<T>(_ location: FileAgentLocation, _ operation: () throws -> T) throws -> T {
        do { return try operation() }
        catch let failure as Failure { throw failure }
        catch {
            let native = error as NSError
            if native.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(native.code)
                || native.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(native.code) {
                throw Failure.access(location)
            }
            throw error
        }
    }

    private func loadJournal() throws {
        guard !loaded else { return }
        if let identity = try Self.identity(journalURL) {
            guard identity.size <= Int64(Self.maximumJournalBytes), identity.kind == UInt32(S_IFREG) else { throw Failure.invalid("Move history is unavailable. No files were changed.") }
            do { journal = try JSONDecoder().decode(MoveJournal.self, from: Data(contentsOf: journalURL)) }
            catch { throw Failure.invalid("Move history could not be read safely. No files were changed.") }
            guard journal.version == 1 else { throw Failure.invalid("This move-history version is unsupported.") }
        }
        loaded = true
    }
    private func update(_ transaction: MoveTransaction) {
        if let index = journal.transactions.firstIndex(where: { $0.id == transaction.id }) { journal.transactions[index] = transaction }
    }
    private func persistJournal() throws {
        // Keep incomplete recovery records; discard only old settled history.
        while journal.transactions.count > 32 {
            guard let index = journal.transactions.dropLast().firstIndex(where: { !["pending", "partial"].contains($0.state) }) else {
                throw Failure.invalid("Move history has unresolved operations. Inspect them before moving more files.")
            }
            journal.transactions.remove(at: index)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(journal)
        guard data.count <= Self.maximumJournalBytes else { throw Failure.invalid("Move history is full. No new file moves were started.") }
        let parent = journalURL.deletingLastPathComponent()
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try data.write(to: journalURL, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)
            let descriptor = open(journalURL.path, O_RDONLY)
            guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { close(descriptor) }
            guard fsync(descriptor) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        } catch { throw Failure.invalid("The private move journal could not be saved. Do not repeat a move until its recorded paths have been checked.") }
    }

    private enum Failure: Error {
        case invalid(String), conflict(String), access(FileAgentLocation)
        var status: FileAgentStatus {
            switch self { case .invalid: return .failed; case .conflict: return .conflict; case .access: return .needsFolderAccess }
        }
        var message: String {
            switch self {
            case .invalid(let value), .conflict(let value): return value
            case .access(let location): return "macOS denied access to " + location.rawValue + ". Choose that folder in Doppiko to grant access; no overwrite or Trash action was used."
            }
        }
        var location: FileAgentLocation? { if case .access(let location) = self { return location }; return nil }
    }
    private struct Identity: Codable, Equatable {
        let device: Int64
        let inode: UInt64
        let kind: UInt32
        let mode: UInt32
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanos: Int64
        let changedSeconds: Int64
        let changedNanos: Int64
        var signature: String { "\(device):\(inode):\(kind):\(mode):\(size):\(modifiedSeconds):\(modifiedNanos):\(changedSeconds):\(changedNanos)" }
        func sameEntry(as other: Identity) -> Bool { device == other.device && inode == other.inode && kind == other.kind }
    }
    private struct Fingerprint: Codable, Equatable {
        let identity: Identity
        let treeSignature: String
        let descendants: Int
    }
    private struct MovePlan: Codable {
        let sourceLocation: FileAgentLocation
        let sourceRelative: String
        let sourcePath: String
        let destinationLocation: FileAgentLocation
        let destinationRelative: String
        let destinationPath: String
        let before: Fingerprint
        var after: Fingerprint?
        func result(didMove: Bool) -> FileAgentMoveResult {
            .init(sourceLocation: sourceLocation, sourcePath: sourceRelative, destinationLocation: destinationLocation,
                  destinationPath: destinationRelative, didMove: didMove)
        }
    }
    private struct MoveTransaction: Codable {
        let id: String
        let createdAt: Date
        let kind: String
        var state: String
        var plans: [MovePlan]
    }
    private struct MoveJournal: Codable { var version = 1; var transactions: [MoveTransaction] = [] }
}
