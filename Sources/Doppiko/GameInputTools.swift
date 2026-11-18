import CoreGraphics
import Foundation

enum GameInputAction: String, Codable, Sendable { case perform, release, status }
enum GameInputRole: String, Codable, CaseIterable, Sendable { case steering, speed, auxiliary }
enum GameInputKey: String, Codable, CaseIterable, Sendable {
    case w = "W", a = "A", s = "S", d = "D", q = "Q", e = "E", r = "R", f = "F"
    case b = "B", i = "I", j = "J", k = "K", l = "L", m = "M", n = "N", o = "O", p = "P", t = "T", u = "U", v = "V", y = "Y"
    case enter = "ENTER", backspace = "BACKSPACE", minus = "-", equal = "=", comma = ",", period = ".", slash = "/"
    case c = "C", g = "G", h = "H", x = "X", z = "Z"
    case up = "UP", down = "DOWN", left = "LEFT", right = "RIGHT", space = "SPACE", shift = "SHIFT", tab = "TAB"
    case one = "1", two = "2", three = "3", four = "4", five = "5", six = "6", seven = "7", eight = "8", nine = "9", zero = "0"
    var code: CGKeyCode {
        switch self {
        case .w: return 13; case .a: return 0; case .s: return 1; case .d: return 2
        case .q: return 12; case .e: return 14; case .r: return 15; case .f: return 3
        case .b: return 11; case .i: return 34; case .j: return 38; case .k: return 40; case .l: return 37
        case .m: return 46; case .n: return 45; case .o: return 31; case .p: return 35; case .t: return 17
        case .u: return 32; case .v: return 9; case .y: return 16; case .enter: return 36; case .backspace: return 51
        case .minus: return 27; case .equal: return 24; case .comma: return 43; case .period: return 47; case .slash: return 44
        case .c: return 8; case .g: return 5; case .h: return 4; case .x: return 7; case .z: return 6
        case .up: return 126; case .down: return 125; case .left: return 123; case .right: return 124
        case .space: return 49; case .shift: return 56; case .tab: return 48
        case .one: return 18; case .two: return 19; case .three: return 20; case .four: return 21; case .five: return 23
        case .six: return 22; case .seven: return 26; case .eight: return 28; case .nine: return 25; case .zero: return 29
        }
    }
    static func parse(_ value: String) -> GameInputKey? {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let aliases = ["ARROWUP": "UP", "ARROWDOWN": "DOWN", "ARROWLEFT": "LEFT", "ARROWRIGHT": "RIGHT",
                       "RETURN": "ENTER", "SPACEBAR": "SPACE", "LEFTSHIFT": "SHIFT"]
        return .init(rawValue: aliases[key] ?? key)
    }
}

struct GameInputRoleCommand: Codable, Sendable {
    let role: GameInputRole
    let keys: [String]
    let durationSeconds: Double
    var x: Double?
    var y: Double?
    var caption: String?
    init(role: GameInputRole, keys: [String], durationSeconds: Double, x: Double? = nil, y: Double? = nil, caption: String? = nil) {
        self.role = role; self.keys = keys; self.durationSeconds = durationSeconds
        self.x = x; self.y = y; self.caption = caption
    }
}
struct GameInputRequest: Codable, Sendable {
    struct PointerTarget: Codable, Sendable { let x: Double; let y: Double }
    var pointer: PointerTarget?
    var action: GameInputAction
    var targetBundleID: String?
    var roles: [GameInputRoleCommand]
    init(action: GameInputAction = .perform, targetBundleID: String? = nil, roles: [GameInputRoleCommand] = []) {
        self.action = action; self.targetBundleID = targetBundleID; self.roles = roles
    }
    private enum CodingKeys: String, CodingKey { case action, targetBundleID, roles, pointer }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(action: try values.decodeIfPresent(GameInputAction.self, forKey: .action) ?? .perform,
            targetBundleID: try values.decodeIfPresent(String.self, forKey: .targetBundleID),
            roles: try values.decodeIfPresent([GameInputRoleCommand].self, forKey: .roles) ?? [])
        pointer = try values.decodeIfPresent(PointerTarget.self, forKey: .pointer)
    }
    init(arguments: [String: Any]) throws {
        self = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: arguments))
    }
}
enum GameInputError: LocalizedError {
    case invalid(String), interrupted(String), busy
    case focusLost(targetPID: pid_t), inputBusy(targetPID: pid_t)

    var resumableTarget: pid_t? {
        switch self {
        case .focusLost(let pid), .inputBusy(let pid): return pid
        default: return nil
        }
    }
    var errorDescription: String? {
        switch self {
        case .invalid(let value), .interrupted(let value): return value
        case .inputBusy: return "Waiting for the input already held at the start of the game action to be released."
        case .focusLost: return "The target game lost focus; owned keys released. The task can pause locally until that same game returns to the foreground."
        case .busy: return "Game input is already running. One coordinated plan owns the input lane."
        }
    }
}

struct GameInputEnvironment: Sendable {
    var frontmostPID: pid_t?
    var screenLocked: Bool
    var emergencyStop: Bool
    var physicalHeldKeys: Set<GameInputKey>
    var targetAlive: Bool
    var otherPhysicalKeysHeld: Bool
    init(frontmostPID: pid_t?, screenLocked: Bool = false, emergencyStop: Bool = false,
         physicalHeldKeys: Set<GameInputKey> = [], targetAlive: Bool = true, otherPhysicalKeysHeld: Bool = false) {
        self.frontmostPID = frontmostPID; self.screenLocked = screenLocked; self.emergencyStop = emergencyStop
        self.physicalHeldKeys = physicalHeldKeys; self.targetAlive = targetAlive; self.otherPhysicalKeysHeld = otherPhysicalKeysHeld
    }
}
struct GameInputIO: Sendable {
    let move: (@Sendable (CGPoint, CGPoint) -> Bool)?
    let pointerLocation: @Sendable () -> CGPoint?
    let send: @Sendable (GameInputKey, Bool) -> Void
    let environment: @Sendable (pid_t) -> GameInputEnvironment
    init(send: @escaping @Sendable (GameInputKey, Bool) -> Void,
         pointerLocation: @escaping @Sendable () -> CGPoint? = { nil },
         move: (@Sendable (CGPoint, CGPoint) -> Bool)? = nil,
         environment: @escaping @Sendable (pid_t) -> GameInputEnvironment) {
        self.pointerLocation = pointerLocation; self.move = move
        self.send = send; self.environment = environment
    }
}

struct GameRoleLease: Sendable {
    let role: GameInputRole
    let keys: Set<GameInputKey>
    let duration: Double
}
enum GameInputPolicy {
    static func leases(_ commands: [GameInputRoleCommand]) throws -> [GameRoleLease] {
        guard (1...3).contains(commands.count), Set(commands.map(\.role)).count == commands.count else {
            throw GameInputError.invalid("Provide one to three distinct steering, speed or auxiliary roles.")
        }
        return try commands.map { command in
            guard command.durationSeconds.isFinite, (0.05...3).contains(command.durationSeconds),
                  (1...6).contains(command.keys.count) else {
                throw GameInputError.invalid("Each role needs 1–6 game keys and a finite 0.05–3 second lease.")
            }
            let keys = try command.keys.map { key -> GameInputKey in
                guard let key = GameInputKey.parse(key) else {
                    throw GameInputError.invalid("Unsupported game key. Command, Option, Control, Escape and system shortcuts are not game controls.")
                }
                return key
            }
            return .init(role: command.role, keys: Set(keys), duration: command.durationSeconds)
        }
    }
    static func combined(_ roles: [GameRoleLease], bundle: String) -> Set<GameInputKey> {
        var keys = roles.reduce(into: Set<GameInputKey>()) { $0.formUnion($1.keys) }
        guard bundle == "app.zanderrroff.motorcoast.mac" else { return keys }
        if !keys.isDisjoint(with: [.a, .left]), !keys.isDisjoint(with: [.d, .right]) {
            keys.subtract([.a, .left, .d, .right])
        }
        // Motor Coast's backward key brakes while moving. Never accelerate
        // against an active brake request, including mixed WASD/arrow bindings.
        if !keys.isDisjoint(with: [.s, .down]) { keys.subtract([.w, .up]) }
        return keys
    }
}

enum GameInputTools {
    static let schemas: [[String: Any]] = [[
        "type": "function", "name": "game_input",
        "description": "Short coordinated keyboard control for a foreground virtual game. No application is launched or activated. Requires its exact targetBundleID. All roles start together and expire independently; only one controller owns the keyboard lane. For Motor Coast use W/UP throttle, A/D or LEFT/RIGHT steer, S/DOWN brake/reverse, SPACE handbrake. Opposite steering neutralizes; braking overrides throttle. Leases are 0.05–3 seconds, not an overall task limit. A completed result confirms only an input lease, never winning, driving progress or finishing the user's task. Inspect a fresh frame after every plan, adapt, and continue until the requested duration/objective is actually achieved or the user stops/a real blocker occurs. Preserve the current observed state, remaining objective and next action in a concise task_state checkpoint. If control does not change the scene, inspect menus, pause state and actual bindings, then change the approach before reporting a specific blocker. Status/release and repeated notes do not advance gameplay. Focus loss releases owned keys and can pause the task locally without model calls or activating an app; when the same live game returns, inspect a fresh frame and create a new plan rather than replaying stale controls. Physical user input during an active lease, Escape, locking or target exit stops control. During a focus pause the user may use other apps; resume only after the same game is foreground and physical keys/buttons have been released for a quiet interval. Role cursors are optional visual targets from the CURRENT full screenshot, never extra OS mice. No promise that every game accepts synthetic keyboard input.",
        "parameters": [
            "type": "object", "properties": [
                "action": ["type": "string", "enum": ["perform", "release", "status"]],
                "targetBundleID": ["type": "string", "description": "Exact foreground game identifier, e.g. app.zanderrroff.motorcoast.mac."],
                "pointer": ["type": "object", "description": "Optional real mouse move during the key hold. Use x/y from the CURRENT full screenshot. Omit for keyboard-only play. This does not click.", "properties": ["x": ["type": "number"], "y": ["type": "number"]], "required": ["x", "y"], "additionalProperties": false],
                "roles": ["type": "array", "maxItems": 3, "items": [
                    "type": "object", "properties": [
                        "role": ["type": "string", "enum": ["steering", "speed", "auxiliary"]],
                        "keys": ["type": "array", "minItems": 1, "maxItems": 6, "items": ["type": "string", "enum": GameInputKey.allCases.map(\.rawValue)]],
                        "durationSeconds": ["type": "number", "minimum": 0.05, "maximum": 3],
                        "x": ["type": "number"], "y": ["type": "number"],
                        "caption": ["type": "string", "description": "Short description of this role's actual target/action, not a success claim."]
                    ], "required": ["role", "keys", "durationSeconds"], "additionalProperties": false
                ]]
            ], "required": ["action"], "additionalProperties": false
        ]
    ]]
}
