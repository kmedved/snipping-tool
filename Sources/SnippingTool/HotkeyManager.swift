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

/// Everything that can have its own global shortcut. Only `.snip` has one by default.
enum HotkeyAction: String, CaseIterable, Codable {
    case snip
    case repeatArea
    case fullScreen
    case textScan
    case scrolling
    case quickCopy
    case quickSave
    case collect

    var title: String {
        switch self {
        case .snip: return "Start a snip"
        case .repeatArea: return "Repeat last area"
        case .fullScreen: return "Capture this display"
        case .textScan: return "Copy text / QR code"
        case .scrolling: return "Scrolling capture"
        case .quickCopy: return "Snip, copy only"
        case .quickSave: return "Snip, save only"
        case .collect: return "Collect snips / copy them all"
        }
    }

    fileprivate var carbonID: UInt32 {
        UInt32(Self.allCases.firstIndex(of: self)! + 1)
    }
}

final class HotkeyManager {
    private static let signature: OSType = 0x534E4950 // 'SNIP'
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: ((HotkeyAction) -> Void)?

    private static var activeInstance: HotkeyManager?

    init() {}

    isolated deinit {
        unregister()
    }

    /// Replaces all registered shortcuts and returns the actions whose shortcut macOS refused.
    @discardableResult
    func register(_ combos: [HotkeyAction: HotkeyCombo], onTrigger: @escaping (HotkeyAction) -> Void) -> Set<HotkeyAction> {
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
            let id = hotKeyID.id
            // Carbon hotkey callbacks run on the main thread's event loop.
            MainActor.assumeIsolated {
                if let action = HotkeyAction.allCases.first(where: { $0.carbonID == id }) {
                    HotkeyManager.activeInstance?.onTrigger?(action)
                }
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
            return Set(combos.keys)
        }

        var refused: Set<HotkeyAction> = []
        for (action, combo) in combos {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                combo.keyCode,
                combo.carbonModifiers,
                EventHotKeyID(signature: HotkeyManager.signature, id: action.carbonID),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
            } else {
                fputs("[SnippingTool] Failed to register \(action.rawValue) hotkey: \(status)\n", stderr)
                refused.insert(action)
            }
        }
        return refused
    }

    func unregister() {
        for ref in hotKeyRefs { UnregisterEventHotKey(ref) }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        if HotkeyManager.activeInstance === self {
            HotkeyManager.activeInstance = nil
        }
    }
}
