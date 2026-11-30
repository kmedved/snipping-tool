import Carbon.HIToolbox
import Foundation

struct HotkeyCombo: Equatable, Codable, Sendable {
    var keyCode: UInt32
    var carbonModifiers: UInt32

    /// Default: Cmd+Shift+2 (free system-wide, next to Cmd+Shift+3/4/5, never collides with Cmd+Shift+S Save As).
    static let defaultSnip = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_2),
        carbonModifiers: UInt32(cmdKey | shiftKey)
    )
}

final class HotkeyManager {
    private static let signature: OSType = 0x534E4950 // 'SNIP'
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    private static var activeInstance: HotkeyManager?

    init() {}

    isolated deinit {
        unregister()
    }

    @discardableResult
    func register(combo: HotkeyCombo, onTrigger: @escaping () -> Void) -> Bool {
        unregister()
        self.onTrigger = onTrigger
        HotkeyManager.activeInstance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, _ in
            guard let eventRef else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == HotkeyManager.signature else {
                return OSStatus(eventNotHandledErr)
            }
            // Carbon hotkey callbacks run on the main thread's event loop.
            MainActor.assumeIsolated {
                HotkeyManager.activeInstance?.onTrigger?()
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        guard installStatus == noErr else {
            fputs("[SnippingTool] Failed to install Carbon event handler: \(installStatus)\n", stderr)
            return false
        }

        let hotKeyID = EventHotKeyID(signature: HotkeyManager.signature, id: 1)
        let regStatus = RegisterEventHotKey(
            combo.keyCode,
            combo.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if regStatus != noErr {
            fputs("[SnippingTool] Failed to register Carbon hotkey: \(regStatus)\n", stderr)
            unregister()
            return false
        }
        return true
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        if HotkeyManager.activeInstance === self {
            HotkeyManager.activeInstance = nil
        }
    }
}
