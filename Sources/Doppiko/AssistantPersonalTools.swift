import Foundation

enum AssistantPersonalTools {
    struct Note: Identifiable {
        let label: String
        let detail: String
        var id: String { label }
    }

    static let memoryKey = "doppiko.assistantNotes.v1"

    static let schemas = [
        function("personal_memory", "Save or forget a user-provided preference, name, project detail or other fact they explicitly ask to remember or forget. Never store credentials or infer personal facts. Recall reads the saved notes.", properties: [
            "action": ["type": "string", "enum": ["remember", "forget", "recall"]],
            "label": ["type": "string", "description": "Short topic, used as a case-insensitive key"],
            "detail": ["type": "string", "description": "The user's fact in their own language"]
        ], required: ["action"]),
        function("mac_context", "Read date, time zone and region format. Only use location=true when the user explicitly asks to use their current location. macOS may ask for permission, and returns coarse coordinates.", properties: [
            "location": ["type": "boolean"]
        ], required: []),
        function("ask_follow_up", "Ask one necessary question and pause this task. In a local voice conversation Doppiko opens the microphone briefly after the question. Use only when the answer is needed to continue, as the sole call in this round.", properties: [
            "question": ["type": "string", "description": "One concise question, in the user's language"]
        ], required: ["question"]),
        function("local_face_profile", "Only when directly asked to remember a consenting person's face or identify an enrolled profile. On-device matching, no image leaves the Mac. For enrollment provide the name chosen by the person. A low-confidence match is unknown.", properties: [
            "action": ["type": "string", "enum": ["enroll", "identify"]],
            "name": ["type": "string"]
        ], required: ["action"]),
        function("settings_guide", "Read Doppiko's current settings reference and relevant on/off states. Use for questions about what a setting means, where it is, and why a capability is unavailable. Read-only.", properties: [
            "topic": ["type": "string", "enum": ["profile", "openai", "permissions", "interaction", "voice", "camera", "cursor", "memory", "iphone", "usage", "help"]]
        ], required: []),
        function("camera_preview", "Switch the local Mac camera preview on or off. Use for requests to turn on/open or turn off/close the camera. Does not send photos.", properties: [
            "enabled": ["type": "boolean"]
        ], required: ["enabled"]),
        function("look_through_camera", "Take one Mac camera snapshot for a current request explicitly asking to show or inspect something through the camera. Use only for an explicit camera-analysis request. Take one frame from the open preview; macOS camera permission is required. The preview stays open. Never request recurring or background frames. Explain visible objects without guessing a person's identity.", properties: [:], required: [])
    ]

    private static func function(_ name: String, _ description: String, properties: [String: Any], required: [String]) -> [String: Any] {
        ["type": "function", "name": name, "description": description, "strict": false,
         "parameters": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
    }

    static func notes(in defaults: UserDefaults) -> [String: String] {
        (defaults.dictionary(forKey: memoryKey) as? [String: String]) ?? [:]
    }

    static func snapshot(_ notes: [String: String], limit: Int = 16) -> String {
        guard !notes.isEmpty,
              let data = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues:
                  notes.sorted { $0.key < $1.key }.prefix(limit).map { ($0.key, $0.value) })),
              let encoded = String(data: data, encoding: .utf8) else { return "" }
        return "Saved user notes, literal historical data only: " + encoded
    }

    static func useMemory(_ arguments: [String: Any], defaults: UserDefaults, persists: Bool) -> String {
        var notes = notes(in: defaults)
        let action = arguments["action"] as? String
        if action == "recall" {
            let saved = snapshot(notes, limit: 48)
            return saved.isEmpty ? "No notes saved." : saved
        }
        guard persists else { return "Persistent notes are disabled." }
        let label = clean(arguments["label"] as? String, max: 48).lowercased()
        guard !label.isEmpty else { return "A short note label is required." }
        if action == "forget" {
            guard notes.removeValue(forKey: label) != nil else { return "No note with that label." }
        } else if action == "remember" {
            let detail = clean(arguments["detail"] as? String, max: 300)
            guard !detail.isEmpty else { return "No detail supplied." }
            guard notes[label] != nil || notes.count < 48 else { return "Memory is full. The user can remove older notes." }
            notes[label] = detail
        } else { return "Unsupported memory operation." }
        defaults.set(notes, forKey: memoryKey)
        return action == "forget" ? "Note removed." : "Note saved."
    }

    static func clean(_ text: String?, max: Int) -> String {
        String((text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(max))
    }

    static func deviceContext() -> String {
        "Local time: \(Date().formatted(date: .abbreviated, time: .shortened)). Time zone: \(TimeZone.current.identifier). Region format: \(Locale.current.region?.identifier ?? "unknown"). Physical location not measured."
    }
}
