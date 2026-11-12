import Foundation

/// A stored value is not a locator or permission. Automatic replacement only
/// proceeds when the currently focused field still has the observed new value.
enum TextRestoreGuard {
    static func sameField(_ expected: DesktopTextObservation, _ current: DesktopTextObservation?) -> Bool {
        guard let current else { return false }
        return current.appBundleID == expected.appBundleID && current.windowTitle == expected.windowTitle
            && current.elementID == expected.elementID && current.elementRole == expected.elementRole
    }

    static func problem(checkpoint: EditCheckpoint, current: DesktopTextObservation?, journal: [EditCheckpoint] = []) -> String? {
        guard EditCheckpointPolicy.normalized(checkpoint) != nil else {
            return "The checkpoint is unavailable or contains protected data."
        }
        guard checkpoint.canRestoreExactly else {
            return "The previous value is a visual estimate or incomplete fragment. Recall it as historical context, inspect the screen and ask for clarification if it is not exact; do not automatically replace a field."
        }
        let latest = journal.last { value in
            value.appBundleID == checkpoint.appBundleID && value.windowTitle == checkpoint.windowTitle
                && value.elementID == checkpoint.elementID && value.elementRole == checkpoint.elementRole
        } ?? checkpoint
        guard latest.hasVerifiedAfter, let expected = latest.after else {
            return "The post-edit value was not observed. Recall the previous value and inspect the current field before choosing a manual action."
        }
        guard let current, current.valueIsComplete, current.source == "accessibility" else {
            return "No complete editable field is focused. Inspect the screen and focus the intended field."
        }
        guard !checkpoint.appBundleID.isEmpty, current.appBundleID == checkpoint.appBundleID,
              current.elementRole == checkpoint.elementRole,
              !checkpoint.elementID.isEmpty, current.elementID == checkpoint.elementID,
              current.windowTitle == checkpoint.windowTitle else {
            return "The current app, window or field differs from this checkpoint. Do not overwrite it; inspect the target and recall the saved value if a manual restoration is needed."
        }
        guard current.value.utf8.elementsEqual(expected.utf8) else {
            return "The field has changed since this edit. Do not overwrite newer content. Explain the conflict and ask which version the user wants."
        }
        return nil
    }
}
