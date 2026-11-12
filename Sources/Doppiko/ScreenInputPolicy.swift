/// Decides whether a request carries the user's current visual context.
/// Hold-to-talk is an explicit screen-and-pointer interaction: a short spoken
/// follow-up or a stationary pointing gesture must not need a magic keyword or
/// a completed circle to retain its release-time screenshot. Typed chat remains
/// text-only unless it asks for visual context. Original artwork needs no
/// desktop image unless the user asks to use something already on screen.
enum ScreenInputPolicy {
    enum Origin { case typed, voice }

    static func needsScreen(origin: Origin, screenEnabled: Bool,
                            createsDrawing: Bool, drawingReferencesScreen: Bool,
                            explicitlyNeedsScreen: Bool, hasMeaningfulGesture: Bool) -> Bool {
        guard screenEnabled else { return false }
        if createsDrawing { return drawingReferencesScreen }
        if origin == .voice { return true }
        return explicitlyNeedsScreen || hasMeaningfulGesture
    }
}
