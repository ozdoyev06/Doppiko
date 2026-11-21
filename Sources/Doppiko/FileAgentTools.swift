import Foundation

enum FileAgentLocation: String, Codable, CaseIterable, Sendable {
    case desktop, documents, downloads, workspace
}
enum FileAgentAction: String, Codable, Sendable { case list, create_folder, move, undo_move }
enum FileAgentStatus: String, Codable, Sendable { case completed, needsFolderAccess, conflict, partialFailure, failed }

struct FileAgentRequest: Codable, Sendable {
    var action: FileAgentAction
    var location: FileAgentLocation
    var path: String
    var paths: [String]
    var destinationLocation: FileAgentLocation
    var destinationFolder: String
    var createDestinationFolder: Bool
    var transactionID: String?
    var offset: Int
    var limit: Int
    var smallestFirst: Bool

    init(action: FileAgentAction, location: FileAgentLocation = .desktop, path: String = "", paths: [String] = [],
         destinationLocation: FileAgentLocation? = nil, destinationFolder: String = "",
         createDestinationFolder: Bool = false, transactionID: String? = nil, offset: Int = 0, limit: Int = 50, smallestFirst: Bool = false) {
        self.action = action; self.location = location; self.path = path; self.paths = paths
        self.destinationLocation = destinationLocation ?? location; self.destinationFolder = destinationFolder
        self.createDestinationFolder = createDestinationFolder; self.transactionID = transactionID
        self.offset = offset; self.limit = limit; self.smallestFirst = smallestFirst
    }
    private enum CodingKeys: String, CodingKey {
        case action, location, path, paths, destinationLocation, destinationFolder, createDestinationFolder, transactionID, offset, limit, smallestFirst
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(action: try values.decode(FileAgentAction.self, forKey: .action),
            location: try values.decodeIfPresent(FileAgentLocation.self, forKey: .location) ?? .desktop,
            path: try values.decodeIfPresent(String.self, forKey: .path) ?? "",
            paths: try values.decodeIfPresent([String].self, forKey: .paths) ?? [],
            destinationLocation: try values.decodeIfPresent(FileAgentLocation.self, forKey: .destinationLocation),
            destinationFolder: try values.decodeIfPresent(String.self, forKey: .destinationFolder) ?? "",
            createDestinationFolder: try values.decodeIfPresent(Bool.self, forKey: .createDestinationFolder) ?? false,
            transactionID: try values.decodeIfPresent(String.self, forKey: .transactionID),
            offset: try values.decodeIfPresent(Int.self, forKey: .offset) ?? 0,
            limit: try values.decodeIfPresent(Int.self, forKey: .limit) ?? 50,
            smallestFirst: try values.decodeIfPresent(Bool.self, forKey: .smallestFirst) ?? false)
    }
    init(arguments: [String: Any]) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: arguments))
    }
}

struct FileAgentEntry: Codable, Sendable {
    let name: String
    let relativePath: String
    let isDirectory: Bool
    let isSymbolicLink: Bool
    let size: Int64
}
struct FileAgentMoveResult: Codable, Sendable {
    let sourceLocation: FileAgentLocation
    let sourcePath: String
    let destinationLocation: FileAgentLocation
    let destinationPath: String
    let didMove: Bool
}
struct FileAgentResult: Codable, Sendable {
    let action: FileAgentAction
    var status: FileAgentStatus
    var message: String
    var entries: [FileAgentEntry] = []
    var moves: [FileAgentMoveResult] = []
    var transactionID: String?
    var accessLocation: FileAgentLocation?
    var totalCount: Int?
    var nextOffset: Int?
    var toolJSON: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"status\":\"failed\"}"
    }
}

/// Plain JSON schema; argument decoding happens before crossing into the actor.
enum FileAgentTools {
    static let schemas: [[String: Any]] = [[
        "type": "function", "name": "file_action",
        "description": "Native file operations in Desktop, Documents, Downloads or Doppiko Workspace. List actual entries before choosing files. Move files/folders into a folder without deleting, trashing or overwriting. Symbolic links move as links. Use undo_move with the returned transactionID to restore unchanged moved entries. A needsFolderAccess result requires the user to choose that folder in Doppiko. Never substitute trash/delete or shell commands for a move.",
        "parameters": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["list", "create_folder", "move", "undo_move"]],
                "location": ["type": "string", "enum": ["desktop", "documents", "downloads", "workspace"]],
                "path": ["type": "string", "description": "Relative folder for list/create_folder; empty lists the location root."],
                "paths": ["type": "array", "maxItems": 100, "items": ["type": "string"], "description": "Exact relative source paths for move; no absolute paths or parent traversal."],
                "destinationLocation": ["type": "string", "enum": ["desktop", "documents", "downloads", "workspace"], "description": "Destination root; defaults to the source location when omitted."],
                "destinationFolder": ["type": "string", "description": "Relative destination folder; empty means that location root."],
                "createDestinationFolder": ["type": "boolean"],
                "offset": ["type": "integer", "minimum": 0, "description": "List pagination offset. Start at 0, then use the returned nextOffset."],
                "smallestFirst": ["type": "boolean", "description": "For list: rank visible regular files by byte size across the whole folder before pagination. Use for smallest-file demonstrations."],
                "limit": ["type": "integer", "minimum": 50, "maximum": 200, "description": "List page size; defaults to 50."],
                "transactionID": ["type": "string", "description": "Returned move transaction to undo; omit to undo the latest completed move."]
            ],
            "required": ["action"], "additionalProperties": false
        ]
    ]]
}
