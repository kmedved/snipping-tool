import AppKit
import Carbon.HIToolbox
import Foundation
import Observation
import ServiceManagement
import SnipCore

enum PostHotkeyBehavior: String, CaseIterable, Codable, Sendable {
    case toast
    case openEditor
    case copyOnly

    var title: String {
        switch self {
        case .toast: return "Floating Thumbnail Toast"
        case .openEditor: return "Open Editor Window"
        case .copyOnly: return "Copy to Clipboard Only"
        }
    }
}

extension HotkeyCombo {
    var displayString: String {
        var parts = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        parts += Self.keyName(for: keyCode)
        return parts
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        return mods
    }

    static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_Space: return "Space"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Grave: return "`"
        default: return "Key(\(keyCode))"
        }
    }
}

@Observable
final class SettingsStore {
    static let allowedDelays = [0, 3, 5, 10]

    private let defaults: UserDefaults

    var hotkey: HotkeyCombo {
        didSet {
            if let data = try? JSONEncoder().encode(hotkey) {
                defaults.set(data, forKey: Keys.hotkey)
            }
            onHotkeysChanged?()
        }
    }

    /// Optional shortcuts for everything other than `.snip`, which lives in `hotkey`.
    var extraHotkeys: [HotkeyAction: HotkeyCombo] {
        didSet {
            store(Dictionary(uniqueKeysWithValues: extraHotkeys.map { ($0.key.rawValue, $0.value) }), Keys.extraHotkeys)
            onHotkeysChanged?()
        }
    }

    var allHotkeys: [HotkeyAction: HotkeyCombo] {
        extraHotkeys.merging([.snip: hotkey]) { _, snip in snip }
    }

    var lastCaptureMode: CaptureMode {
        didSet { defaults.set(lastCaptureMode.rawValue, forKey: Keys.lastCaptureMode) }
    }

    var delaySeconds: Int {
        didSet { defaults.set(delaySeconds, forKey: Keys.delaySeconds) }
    }

    var postHotkeyBehavior: PostHotkeyBehavior {
        didSet { defaults.set(postHotkeyBehavior.rawValue, forKey: Keys.postHotkeyBehavior) }
    }

    var copyAt1x: Bool {
        didSet { defaults.set(copyAt1x, forKey: Keys.copyAt1x) }
    }

    var autoCopyOnCapture: Bool {
        didSet { defaults.set(autoCopyOnCapture, forKey: Keys.autoCopyOnCapture) }
    }

    var autoSaveEnabled: Bool {
        didSet { defaults.set(autoSaveEnabled, forKey: Keys.autoSaveEnabled) }
    }

    var autoSaveFolderPath: String {
        didSet { defaults.set(autoSaveFolderPath, forKey: Keys.autoSaveFolderPath) }
    }

    var windowCaptureIsolatedDefault: Bool {
        didSet { defaults.set(windowCaptureIsolatedDefault, forKey: Keys.windowCaptureIsolatedDefault) }
    }

    var adjustBeforeCapture: Bool {
        didSet { defaults.set(adjustBeforeCapture, forKey: Keys.adjustBeforeCapture) }
    }

    var includeCursor: Bool {
        didSet { defaults.set(includeCursor, forKey: Keys.includeCursor) }
    }

    var overlayLoupe: Bool {
        didSet { defaults.set(overlayLoupe, forKey: Keys.overlayLoupe) }
    }

    var overlayGuides: Bool {
        didSet { defaults.set(overlayGuides, forKey: Keys.overlayGuides) }
    }

    var lastRegion: OverlayRegion? {
        didSet { store(lastRegion, Keys.lastRegion) }
    }

    /// Shell command run on a snip's file; `{file}` stands for its quoted path.
    var snipCommand: String {
        didSet { defaults.set(snipCommand, forKey: Keys.snipCommand) }
    }

    var runCommandAutomatically: Bool {
        didSet { defaults.set(runCommandAutomatically, forKey: Keys.runCommandAutomatically) }
    }

    var hasSnipCommand: Bool {
        !snipCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var exportQuality: Double {
        didSet { defaults.set(exportQuality, forKey: Keys.exportQuality) }
    }

    var lastBackdrop: BackdropStyle {
        didSet { store(lastBackdrop, Keys.lastBackdrop) }
    }

    var escCopiesAndClosesEditor: Bool {
        didSet { defaults.set(escCopiesAndClosesEditor, forKey: Keys.escCopiesAndClosesEditor) }
    }

    var ocrRemoveLineBreaks: Bool {
        didSet { defaults.set(ocrRemoveLineBreaks, forKey: Keys.ocrRemoveLineBreaks) }
    }

    var lastEditorToolRaw: String {
        didSet { defaults.set(lastEditorToolRaw, forKey: Keys.lastEditorToolRaw) }
    }

    var lastStrokeColor: SRGBColor {
        didSet {
            if let data = try? JSONEncoder().encode(lastStrokeColor) {
                defaults.set(data, forKey: Keys.lastStrokeColor)
            }
        }
    }

    var lastHighlighterColor: SRGBColor {
        didSet {
            if let data = try? JSONEncoder().encode(lastHighlighterColor) {
                defaults.set(data, forKey: Keys.lastHighlighterColor)
            }
        }
    }

    var lastStrokeWidthPt: Double {
        didSet { defaults.set(lastStrokeWidthPt, forKey: Keys.lastStrokeWidthPt) }
    }

    var lastHighlighterWidthPt: Double {
        didSet { defaults.set(lastHighlighterWidthPt, forKey: Keys.lastHighlighterWidthPt) }
    }

    var lastTextFontSizePt: Double {
        didSet { defaults.set(lastTextFontSizePt, forKey: Keys.lastTextFontSizePt) }
    }

    var lastShapeFilled: Bool {
        didSet { defaults.set(lastShapeFilled, forKey: Keys.lastShapeFilled) }
    }

    /// `nil` fills shapes with their outline color.
    var lastShapeFillColor: SRGBColor? {
        didSet { store(lastShapeFillColor, Keys.lastShapeFillColor) }
    }

    var lastTextHasBackdrop: Bool {
        didSet { defaults.set(lastTextHasBackdrop, forKey: Keys.lastTextHasBackdrop) }
    }

    /// `nil` picks a contrasting pill automatically.
    var lastTextBackgroundColor: SRGBColor? {
        didSet { store(lastTextBackgroundColor, Keys.lastTextBackgroundColor) }
    }

    /// Actions whose shortcut macOS refused to register.
    var refusedHotkeys: Set<HotkeyAction> = []
    var launchAtLoginEnabled: Bool = false
    var launchAtLoginError: String?

    var onHotkeysChanged: (() -> Void)?

    private func store<T: Encodable>(_ value: T?, _ key: String) {
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String, from defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private enum Keys {
        static let hotkey = "settings.hotkey"
        static let lastCaptureMode = "settings.lastCaptureMode"
        static let delaySeconds = "settings.delaySeconds"
        static let postHotkeyBehavior = "settings.postHotkeyBehavior"
        static let copyAt1x = "settings.copyAt1x"
        static let autoCopyOnCapture = "settings.autoCopyOnCapture"
        static let autoSaveEnabled = "settings.autoSaveEnabled"
        static let autoSaveFolderPath = "settings.autoSaveFolderPath"
        static let windowCaptureIsolatedDefault = "settings.windowCaptureIsolatedDefault"
        static let escCopiesAndClosesEditor = "settings.escCopiesAndClosesEditor"
        static let ocrRemoveLineBreaks = "settings.ocrRemoveLineBreaks"
        static let lastEditorToolRaw = "settings.lastEditorToolRaw"
        static let lastStrokeColor = "settings.lastStrokeColor"
        static let lastHighlighterColor = "settings.lastHighlighterColor"
        static let lastStrokeWidthPt = "settings.lastStrokeWidthPt"
        static let lastHighlighterWidthPt = "settings.lastHighlighterWidthPt"
        static let lastTextFontSizePt = "settings.lastTextFontSizePt"
        static let lastShapeFilled = "settings.lastShapeFilled"
        static let lastTextHasBackdrop = "settings.lastTextHasBackdrop"
        static let extraHotkeys = "settings.extraHotkeys"
        static let adjustBeforeCapture = "settings.adjustBeforeCapture"
        static let includeCursor = "settings.includeCursor"
        static let overlayLoupe = "settings.overlayLoupe"
        static let overlayGuides = "settings.overlayGuides"
        static let lastRegion = "settings.lastRegion"
        static let snipCommand = "settings.snipCommand"
        static let runCommandAutomatically = "settings.runCommandAutomatically"
        static let exportQuality = "settings.exportQuality"
        static let lastBackdrop = "settings.lastBackdrop"
        static let lastShapeFillColor = "settings.lastShapeFillColor"
        static let lastTextBackgroundColor = "settings.lastTextBackgroundColor"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let data = defaults.data(forKey: Keys.hotkey),
           let decoded = try? JSONDecoder().decode(HotkeyCombo.self, from: data)
        {
            self.hotkey = decoded
        } else {
            self.hotkey = .defaultSnip
        }

        var extras: [HotkeyAction: HotkeyCombo] = [:]
        for (raw, combo) in Self.load([String: HotkeyCombo].self, Keys.extraHotkeys, from: defaults) ?? [:] {
            if let action = HotkeyAction(rawValue: raw), action != .snip { extras[action] = combo }
        }
        self.extraHotkeys = extras
        self.adjustBeforeCapture = defaults.bool(forKey: Keys.adjustBeforeCapture)
        self.includeCursor = defaults.bool(forKey: Keys.includeCursor)
        self.overlayLoupe = defaults.bool(forKey: Keys.overlayLoupe)
        self.overlayGuides = defaults.bool(forKey: Keys.overlayGuides)
        self.lastRegion = Self.load(OverlayRegion.self, Keys.lastRegion, from: defaults)
        self.snipCommand = defaults.string(forKey: Keys.snipCommand) ?? ""
        self.runCommandAutomatically = defaults.bool(forKey: Keys.runCommandAutomatically)
        self.exportQuality = defaults.object(forKey: Keys.exportQuality) as? Double ?? 0.9
        self.lastBackdrop = Self.load(BackdropStyle.self, Keys.lastBackdrop, from: defaults) ?? .ocean
        self.lastShapeFillColor = Self.load(SRGBColor.self, Keys.lastShapeFillColor, from: defaults)
        self.lastTextBackgroundColor = Self.load(SRGBColor.self, Keys.lastTextBackgroundColor, from: defaults)

        if let raw = defaults.string(forKey: Keys.lastCaptureMode),
           let mode = CaptureMode(rawValue: raw)
        {
            self.lastCaptureMode = mode
        } else {
            self.lastCaptureMode = .rectangle
        }

        let storedDelay = defaults.integer(forKey: Keys.delaySeconds)
        self.delaySeconds = Self.allowedDelays.contains(storedDelay) ? storedDelay : 0

        if let raw = defaults.string(forKey: Keys.postHotkeyBehavior),
           let behavior = PostHotkeyBehavior(rawValue: raw)
        {
            self.postHotkeyBehavior = behavior
        } else {
            self.postHotkeyBehavior = .toast
        }

        self.copyAt1x = defaults.object(forKey: Keys.copyAt1x) as? Bool ?? false
        self.autoCopyOnCapture = defaults.object(forKey: Keys.autoCopyOnCapture) as? Bool ?? true
        self.autoSaveEnabled = defaults.object(forKey: Keys.autoSaveEnabled) as? Bool ?? true
        self.autoSaveFolderPath = defaults.string(forKey: Keys.autoSaveFolderPath) ?? Self.defaultAutoSaveFolderPath()
        self.windowCaptureIsolatedDefault = defaults.object(forKey: Keys.windowCaptureIsolatedDefault) as? Bool ?? false
        self.escCopiesAndClosesEditor = defaults.object(forKey: Keys.escCopiesAndClosesEditor) as? Bool ?? false
        self.ocrRemoveLineBreaks = defaults.object(forKey: Keys.ocrRemoveLineBreaks) as? Bool ?? false
        self.lastEditorToolRaw = defaults.string(forKey: Keys.lastEditorToolRaw) ?? "pen"
        if let data = defaults.data(forKey: Keys.lastStrokeColor),
           let c = try? JSONDecoder().decode(SRGBColor.self, from: data)
        {
            self.lastStrokeColor = c
        } else {
            self.lastStrokeColor = .red
        }
        if let data = defaults.data(forKey: Keys.lastHighlighterColor),
           let c = try? JSONDecoder().decode(SRGBColor.self, from: data)
        {
            self.lastHighlighterColor = c
        } else {
            self.lastHighlighterColor = .yellow
        }
        let sw = defaults.double(forKey: Keys.lastStrokeWidthPt)
        self.lastStrokeWidthPt = sw > 0 ? sw : 3.5
        let hw = defaults.double(forKey: Keys.lastHighlighterWidthPt)
        self.lastHighlighterWidthPt = hw > 0 ? hw : 18.0
        let tf = defaults.double(forKey: Keys.lastTextFontSizePt)
        self.lastTextFontSizePt = tf > 0 ? tf : 18.0
        self.lastShapeFilled = defaults.object(forKey: Keys.lastShapeFilled) as? Bool ?? false
        self.lastTextHasBackdrop = defaults.object(forKey: Keys.lastTextHasBackdrop) as? Bool ?? true

        refreshLaunchAtLoginStatus()
    }

    var autoSaveFolderURL: URL {
        URL(fileURLWithPath: (autoSaveFolderPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            launchAtLoginError = error.localizedDescription
            refreshLaunchAtLoginStatus()
            fputs("[SnippingTool] SMAppService toggle failed: \(error.localizedDescription)\n", stderr)
        }
    }

    /// Defaults to the user's `com.apple.screencapture location` if explicitly set (and not Desktop),
    /// otherwise `~/Pictures/Screenshots`.
    static func defaultAutoSaveFolderPath() -> String {
        let fallback = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Screenshots", isDirectory: true).path
        if let screencaptureDefaults = UserDefaults(suiteName: "com.apple.screencapture"),
           let configured = screencaptureDefaults.string(forKey: "location"),
           !configured.isEmpty
        {
            let expanded = (configured as NSString).expandingTildeInPath
            let desktop = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop").path
            if expanded != desktop {
                return expanded
            }
        }
        return fallback
    }
}
