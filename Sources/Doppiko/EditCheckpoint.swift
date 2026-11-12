import Foundation

/// Historical field values only. Matching an old target is not permission to
/// edit it: the current screen and focused field must be checked again.
struct EditCheckpoint: Codable, Hashable, Identifiable {
    var id: UUID
    var taskID: UUID?
    var appBundleID: String
    var appName: String
    var windowTitle: String
    var elementRole: String
    var elementID: String
    var elementLabel: String
    var before: String
    var selectedBefore: String?
    var after: String?
    var intendedAfter: String?
    var source: String
    var beforeIsComplete: Bool
    var afterIsVerified: Bool
    var createdAt: Date

    init(id: UUID = UUID(), taskID: UUID? = nil, appBundleID: String = "", appName: String = "",
         windowTitle: String = "", elementRole: String = "AXTextField", elementID: String = "",
         elementLabel: String = "", before: String, selectedBefore: String? = nil, after: String? = nil, intendedAfter: String? = nil,
         source: String = "accessibility", beforeIsComplete: Bool = true, afterIsVerified: Bool = false,
         createdAt: Date = Date()) {
        self.id = id; self.taskID = taskID; self.appBundleID = appBundleID; self.appName = appName
        self.windowTitle = windowTitle; self.elementRole = elementRole; self.elementID = elementID
        self.elementLabel = elementLabel; self.before = before; self.selectedBefore = selectedBefore; self.after = after
        self.intendedAfter = intendedAfter; self.source = source; self.beforeIsComplete = beforeIsComplete
        self.afterIsVerified = afterIsVerified; self.createdAt = createdAt
    }

    var canRestoreExactly: Bool {
        beforeIsComplete && source == "accessibility" && before.unicodeScalars.count <= EditCheckpointPolicy.maximumValueLength
    }

    var hasVerifiedAfter: Bool {
        afterIsVerified && after.map { $0.unicodeScalars.count <= EditCheckpointPolicy.maximumValueLength } == true
    }

    /// Generated status is safe to include alongside quoted historical values.
    /// An intended insertion is never presented as the field's observed value.
    var status: String {
        let previous = canRestoreExactly ? "complete_accessibility_previous_value" : (source == "accessibility" && selectedBefore != nil ? "exact_selected_text_only_not_the_entire_field" : "previous_fragment_or_visual_estimate")
        if hasVerifiedAfter { return previous + "; post_edit_value_observed" }
        if intendedAfter != nil { return previous + "; intended_change_only_not_verified" }
        return previous + "; post_edit_value_unknown"
    }

    /// A label is only a fallback identity. Two unlabeled, unidentified fields
    /// must not be merged merely because they belonged to the same window.
    var matchingKey: String? {
        guard !appBundleID.isEmpty || !appName.isEmpty else { return nil }
        let field: [String]
        if !elementID.isEmpty { field = ["id", elementID] }
        else if !elementLabel.isEmpty { field = ["label", elementRole, elementLabel] }
        else { return nil }
        let parts = [appBundleID, appName, windowTitle] + field
        return (try? JSONSerialization.data(withJSONObject: parts)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private enum CodingKeys: String, CodingKey {
        case id, taskID, appBundleID, appName, windowTitle, elementRole, elementID, elementLabel
        case before, selectedBefore, after, intendedAfter, source, beforeIsComplete, afterIsVerified, createdAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        taskID = try values.decodeIfPresent(UUID.self, forKey: .taskID)
        appBundleID = try values.decodeIfPresent(String.self, forKey: .appBundleID) ?? ""
        appName = try values.decodeIfPresent(String.self, forKey: .appName) ?? ""
        windowTitle = try values.decodeIfPresent(String.self, forKey: .windowTitle) ?? ""
        elementRole = try values.decodeIfPresent(String.self, forKey: .elementRole) ?? "AXTextField"
        elementID = try values.decodeIfPresent(String.self, forKey: .elementID) ?? ""
        elementLabel = try values.decodeIfPresent(String.self, forKey: .elementLabel) ?? ""
        before = try values.decodeIfPresent(String.self, forKey: .before) ?? ""
        selectedBefore = try values.decodeIfPresent(String.self, forKey: .selectedBefore)
        after = try values.decodeIfPresent(String.self, forKey: .after)
        intendedAfter = try values.decodeIfPresent(String.self, forKey: .intendedAfter)
        source = try values.decodeIfPresent(String.self, forKey: .source) ?? "model_visual"
        beforeIsComplete = try values.decodeIfPresent(Bool.self, forKey: .beforeIsComplete) ?? false
        afterIsVerified = try values.decodeIfPresent(Bool.self, forKey: .afterIsVerified) ?? false
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
    }
}

enum EditCheckpointPolicy {
    static let maximumRecords = 24
    static let maximumValueLength = 4_000

    /// Known credential patterns are a conservative extra check, not a claim
    /// that arbitrary secrets can be recognized from their text alone.
    static func normalized(_ checkpoint: EditCheckpoint, isSecure: Bool = false) -> EditCheckpoint? {
        let identity = [checkpoint.elementRole, checkpoint.elementID, checkpoint.elementLabel]
            .joined(separator: " ").lowercased()
        let credentialFields = ["secure", "password", "passwd", "passcode", "парол", "api_key", "api-key", "api key", "apikey",
                                "access_token", "accesstoken", "secret", "verification code", "verificationcode", "one-time code", "код подтверждения", "cvv", "pin code"]
        guard !isSecure, !credentialFields.contains(where: identity.contains) else { return nil }
        let contents = [checkpoint.before, checkpoint.selectedBefore ?? "", checkpoint.after ?? "", checkpoint.intendedAfter ?? "",
                        checkpoint.appName, checkpoint.appBundleID, checkpoint.windowTitle, checkpoint.elementLabel, checkpoint.elementID]
        guard !contents.contains(where: containsKnownCredential), checkpoint.createdAt.timeIntervalSince1970.isFinite else { return nil }
        var value = checkpoint
        value.source = metadata(value.source, limit: 32).lowercased()
        guard ["accessibility", "model_visual"].contains(value.source) else { return nil }
        value.appBundleID = metadata(value.appBundleID, limit: 200)
        value.appName = metadata(value.appName, limit: 100)
        value.windowTitle = metadata(value.windowTitle, limit: 300)
        value.elementRole = metadata(value.elementRole, limit: 80)
        value.elementID = metadata(value.elementID, limit: 200)
        value.elementLabel = metadata(value.elementLabel, limit: 200)
        guard !value.appBundleID.isEmpty || !value.appName.isEmpty else { return nil }
        // Values are deliberately not trimmed or Unicode-normalized. A long
        // value is explicitly a fragment and can never claim exact recovery.
        if let selected = value.selectedBefore, selected.unicodeScalars.count > maximumValueLength {
            value.selectedBefore = nil
        }
        if value.before.unicodeScalars.count > maximumValueLength {
            value.before = String(value.before.unicodeScalars.prefix(maximumValueLength))
            value.beforeIsComplete = false
        }
        if let after = value.after, after.unicodeScalars.count > maximumValueLength {
            value.after = String(after.unicodeScalars.prefix(maximumValueLength))
            value.afterIsVerified = false
        }
        if value.after == nil { value.afterIsVerified = false }
        if let intended = value.intendedAfter, intended.unicodeScalars.count > maximumValueLength {
            value.intendedAfter = String(intended.unicodeScalars.prefix(maximumValueLength))
        }
        return value
    }

    /// Keep the newest revision of an ID, then the 24 most recent records.
    /// Equal timestamps preserve input order, including ISO8601-restored dates.
    static func bounded(_ checkpoints: [EditCheckpoint]) -> [EditCheckpoint] {
        var latest: [UUID: (index: Int, value: EditCheckpoint)] = [:]
        for (index, checkpoint) in checkpoints.enumerated() {
            if let value = normalized(checkpoint) { latest[value.id] = (index, value) }
        }
        return latest.values.sorted {
            $0.value.createdAt == $1.value.createdAt ? $0.index < $1.index : $0.value.createdAt < $1.value.createdAt
        }.suffix(maximumRecords).map { $0.value }
    }

    static func containsKnownCredential(_ text: String) -> Bool {
        let patterns = [#"sk-(?:proj-)?[A-Za-z0-9_-]{20,}"#,
                        #"(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"#,
                        #"-----BEGIN (?:RSA |EC |OPENSSH |DSA )?PRIVATE KEY-----"#,
                        #"(?i)(?:Bearer|Basic)\s+[A-Za-z0-9_+/.=-]{12,}"#,
                        #"(?i)[\"']?(?:api[_ -]?key|password|пароль|token)[\"']?\s*[:=]\s*[\"']?[^\s\"',;}]+"#]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    private static func metadata(_ value: String, limit: Int) -> String {
        String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }
}
