import Foundation

enum SettingsGuide {
    private static let topics: [String: String] = [
        "profile": "Profile: language sets the default reply and UI language, display name controls how Doppiko addresses the user, motion sets animation intensity, voice selects the OpenAI speech voice, and setup can be replayed.",
        "openai": "OpenAI: add or remove the API key, or use Check connection. The key stays in macOS Keychain. The app does not expose or read the key back into chat.",
        "permissions": "Mac access: grant Microphone for voice input, Screen Recording for screen context, and Accessibility for native clicks and keyboard input. These permissions are managed by macOS. Camera has its own permission. Location is requested separately when needed.",
        "interaction": "Interaction: Screen context controls access to Mac screenshots. Computer actions controls native UI input and application actions. Web search offers OpenAI web search. Spoken replies controls automatic voice playback. Keep on top affects the Doppiko window. The Responses API selects tools in the current pipeline.",
        "voice": "Voice input: Keyboard shortcuts enables global shortcuts. Hold to talk sets the recording chord. Launch when closed uses the shortcut helper. Say Doppiko enables the local wake word. Release the chord to transcribe through OpenAI. Escape stops the current operation.",
        "camera": "Camera: an open preview stays local until the user requests visual analysis. Each such request may send one enhanced frame to OpenAI without a second confirmation. Close the camera preview to prevent further camera snapshots. Local face profiles use a separate on-device flow and can be deleted in Memory.",
        "cursor": "AI pointer settings control cursor appearance and input mode. System mode moves the Mac pointer, assistant mode can show a separate indicator. Alternate cursor appearance does not grant macOS permissions. Reduced motion shortens or disables effects.",
        "memory": "Memory: saved notes are available across chats and can be removed individually. Face profiles are stored separately in local Keychain and can be deleted here. Chat history can be searched or deleted in History.",
        "iphone": "iPhone companion: pair on the local network using the Mac confirmation code. The iPhone can submit requests and view or control the Mac if the relevant permissions and settings are enabled. Revoke trusted iPhone control in Mac settings.",
        "usage": "Usage: the switch enables or disables Doppiko's own spending cap. Figures are estimates rather than the user's OpenAI balance. OpenAI quota and service limits still apply.",
        "help": "To open settings, use the Settings button in the Doppiko window. The settings guide tool is read-only. Give the actual control name and location. Do not claim to have changed a setting merely by reading it."
    ]

    static func document(topic: String?) -> String {
        if let topic, let entry = topics[topic] { return entry }
        return topics.sorted { $0.key < $1.key }.map { $0.value }.joined(separator: "\n")
    }
}
