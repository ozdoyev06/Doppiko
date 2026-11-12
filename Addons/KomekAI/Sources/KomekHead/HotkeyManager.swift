import Carbon
import Foundation

/// System-wide emergency pause: Control + Shift + K, no extra app required.
final class HotkeyManager {
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private(set) var isRegistered = false
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData -> OSStatus in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.id == 1, id.signature == 0x4B4D4B48 else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            manager.action()
            return noErr
        }, 1, &type, userInfo, &handler)
        let id = EventHotKeyID(signature: 0x4B4D4B48, id: 1) // KMKH
        guard installed == noErr else { return }
        isRegistered = RegisterEventHotKey(UInt32(kVK_ANSI_K), UInt32(controlKey | shiftKey),
                            id, GetApplicationEventTarget(), 0, &hotkey) == noErr
    }

    deinit {
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
    }
}
