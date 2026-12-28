import AppKit
import Carbon.HIToolbox
import Foundation
import Observation
import SnipCore
import SwiftUI

@Observable
final class HotkeyRecorderState {
    /// The action whose shortcut is being recorded.
    var recording: HotkeyAction?
    var problem: (action: HotkeyAction, message: String)?
}

/// Native zero-dependency Carbon shortcut recorder using a custom AppKit responder view.
private final class HotkeyCaptureNSView: NSView {
    var onRecord: ((HotkeyCombo) -> Void)?
    var onCancel: (() -> Void)?
    var onInvalid: ((String) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            onCancel?()
            return
        }

        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let keyCode = UInt32(event.keyCode)
        let isFunctionKey = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
            kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16,
        ].contains(Int(keyCode))

        // macOS 15+ rejects bare Option or Option+Shift global shortcuts; require Cmd/Ctrl or a Function key.
        let hasCmdOrCtrl = flags.contains(.command) || flags.contains(.control)
        if !hasCmdOrCtrl && !isFunctionKey {
            onInvalid?("Include ⌘ or ⌃ (or use a Function key like F13).")
            return
        }

        let combo = HotkeyCombo(
            keyCode: keyCode,
            carbonModifiers: HotkeyCombo.carbonModifiers(from: flags)
        )
        onRecord?(combo)
    }
}

private struct HotkeyRecorderButton: NSViewRepresentable {
    let action: HotkeyAction
    let settings: SettingsStore
    let recorderState: HotkeyRecorderState
    let onRecordingChanged: (Bool) -> Void

    private var isRecording: Bool { recorderState.recording == action }

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 150, height: 26))
        let captureView = HotkeyCaptureNSView(frame: container.bounds)
        captureView.autoresizingMask = [.width, .height]
        captureView.onRecord = { combo in
            if let other = settings.allHotkeys.first(where: { $0.value == combo && $0.key != action }) {
                recorderState.problem = (action, "\(combo.displayString) is already used for “\(other.key.title)”.")
                return
            }
            recorderState.problem = nil
            recorderState.recording = nil
            if action == .snip { settings.hotkey = combo } else { settings.extraHotkeys[action] = combo }
            onRecordingChanged(false)
        }
        captureView.onCancel = {
            recorderState.recording = nil
            recorderState.problem = nil
            onRecordingChanged(false)
        }
        captureView.onInvalid = { msg in
            recorderState.problem = (action, msg)
        }

        let button = NSButton(frame: container.bounds)
        button.autoresizingMask = [.width, .height]
        button.bezelStyle = .rounded
        button.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        let toggle = ClosureAction {
            recorderState.problem = nil
            recorderState.recording = recorderState.recording == action ? nil : action
            onRecordingChanged(recorderState.recording != nil)
            if recorderState.recording == action {
                captureView.window?.makeFirstResponder(captureView)
            }
        }
        button.target = toggle
        button.action = #selector(ClosureAction.invoke)
        objc_setAssociatedObject(button, "action", toggle, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        container.addSubview(captureView)
        container.addSubview(button)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let button = nsView.subviews.compactMap({ $0 as? NSButton }).first {
            button.title = isRecording ? "Press shortcut…" : settings.allHotkeys[action]?.displayString ?? "None"
        }
        if isRecording, let capture = nsView.subviews.first(where: { $0 is HotkeyCaptureNSView }) {
            capture.window?.makeFirstResponder(capture)
        }
    }
}

private struct SettingsContentView: View {
    let settings: SettingsStore
    let recorderState: HotkeyRecorderState
    let onRecordingChanged: (Bool) -> Void
    let onChooseFolder: () -> Void
    let onRevealFolder: () -> Void
    let onOpenPermissions: () -> Void

    var body: some View {
        TabView {
            Tab("Capture", systemImage: "scissors") { captureTab }
            Tab("After Snip", systemImage: "square.and.arrow.up") { afterSnipTab }
            Tab("Shortcuts", systemImage: "keyboard") { shortcutsTab }
            Tab("General", systemImage: "gearshape") { generalTab }
        }
        .padding(16)
        .frame(width: 580, height: 470)
    }

    private func toggle(_ title: String, _ key: ReferenceWritableKeyPath<SettingsStore, Bool>, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(title, isOn: Binding(get: { settings[keyPath: key] }, set: { settings[keyPath: key] = $0 }))
            if let note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
            }
        }
    }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            content()
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var captureTab: some View {
        page {
            toggle(
                "Adjust the selection before capturing",
                \.adjustBeforeCapture,
                note: "Off: releasing the mouse captures right away, and holding ⌃ as you release lets you adjust. On: the other way round."
            )
            toggle("Include the mouse pointer", \.includeCursor)
            toggle("Always show the magnifier", \.overlayLoupe, note: "Press M while snipping to switch it, or hold ⌥ to peek.")
            toggle("Show crosshair guides", \.overlayGuides, note: "Press G while snipping to switch them.")
            toggle(
                "Capture windows on their own, without anything overlapping them",
                \.windowCaptureIsolatedDefault,
                note: "In Window mode, ⌥-click does the opposite of this setting."
            )
        }
    }

    private var afterSnipTab: some View {
        page {
            Picker("Then:", selection: Binding(
                get: { settings.postHotkeyBehavior },
                set: { settings.postHotkeyBehavior = $0 }
            )) {
                ForEach(PostHotkeyBehavior.allCases, id: \.self) { behavior in
                    Text(behavior.title).tag(behavior)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()

            toggle("Copy each snip to the clipboard", \.autoCopyOnCapture)
                .disabled(settings.postHotkeyBehavior == .copyOnly)
            toggle("Copy at 1× size", \.copyAt1x, note: "Stops Retina snips pasting at double size in Slack, Chrome and Docs.")

            Divider()

            toggle("Save each snip as a PNG", \.autoSaveEnabled, note: "Edits and redactions update the saved file.")
            HStack {
                Text(settings.autoSaveFolderPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose…", action: onChooseFolder)
                Button("Reveal", action: onRevealFolder)
            }
            .controlSize(.small)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Run a command on a snip")
                TextField("e.g. ~/bin/upload {file}", text: Binding(
                    get: { settings.snipCommand },
                    set: { settings.snipCommand = $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                Text("{file} becomes the snip’s path. If the command prints a web link, the link is copied.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                toggle(
                    "Run it automatically after every snip",
                    \.runCommandAutomatically,
                    note: "It gets the snip before you can edit or redact it. Leave this off to run it yourself from the thumbnail or the editor’s ••• menu."
                )
                .disabled(!settings.hasSnipCommand)
            }
        }
    }

    private var shortcutsTab: some View {
        page {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                ForEach(HotkeyAction.allCases, id: \.self) { action in
                    GridRow {
                        Text(action.title)
                        HotkeyRecorderButton(
                            action: action,
                            settings: settings,
                            recorderState: recorderState,
                            onRecordingChanged: onRecordingChanged
                        )
                        .frame(width: 150, height: 26)
                        if action == .snip {
                            Button("Reset (⌘⇧2)") { clearRecording(); settings.hotkey = .defaultSnip }
                                .controlSize(.small)
                        } else {
                            Button("Clear") { clearRecording(); settings.extraHotkeys[action] = nil }
                                .controlSize(.small)
                                .disabled(settings.extraHotkeys[action] == nil)
                        }
                    }
                }
            }
            if let problem = recorderState.problem {
                Text(problem.message).font(.caption).foregroundStyle(.red)
            } else if !settings.refusedHotkeys.isEmpty {
                let names = HotkeyAction.allCases.filter(settings.refusedHotkeys.contains).map { "“\($0.title)”" }.joined(separator: ", ")
                Text("macOS wouldn’t accept the shortcut for \(names). Pick another.")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                Text("Shortcuts need ⌘ or ⌃, or a function key. F13 is Print Screen on PC keyboards.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func clearRecording() {
        recorderState.recording = nil
        recorderState.problem = nil
        onRecordingChanged(false)
    }

    private var generalTab: some View {
        page {
            toggle("Press Esc in the editor to copy and close", \.escCopiesAndClosesEditor)
            toggle("Remove single line breaks when copying recognized text", \.ocrRemoveLineBreaks)
            Divider()
            HStack {
                Toggle("Launch Snipping Tool at login", isOn: Binding(
                    get: { settings.launchAtLoginEnabled },
                    set: { settings.setLaunchAtLogin($0) }
                ))
                Spacer()
                Button("Permissions…", action: onOpenPermissions)
                    .controlSize(.small)
            }
            if let err = settings.launchAtLoginError {
                Text("Login item error: \(err)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let settings: SettingsStore
    private let autoSaveStore: AutoSaveStore
    private let recorderState = HotkeyRecorderState()
    private var window: NSWindow?

    var onOpenPermissions: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    var onHotkeyRecordingChanged: ((Bool) -> Void)?

    var isVisible: Bool { window?.isVisible == true }
    var nsWindow: NSWindow? { window }

    init(settings: SettingsStore, autoSaveStore: AutoSaveStore) {
        self.settings = settings
        self.autoSaveStore = autoSaveStore
        super.init()
    }

    func show() {
        settings.refreshLaunchAtLoginStatus()
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            onVisibilityChanged?(true)
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                existing.makeKeyAndOrderFront(nil)
            }
            return
        }

        let view = SettingsContentView(
            settings: settings,
            recorderState: recorderState,
            onRecordingChanged: { [weak self] recording in
                self?.onHotkeyRecordingChanged?(recording)
            },
            onChooseFolder: { [weak self] in self?.chooseAutoSaveFolder() },
            onRevealFolder: { [weak self] in
                guard let url = self?.settings.autoSaveFolderURL else { return }
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                NSWorkspace.shared.open(url)
            },
            onOpenPermissions: { [weak self] in self?.onOpenPermissions?() }
        )

        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Snipping Tool Settings"
        win.contentView = hosting
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        self.window = win

        win.makeKeyAndOrderFront(nil)
        onVisibilityChanged?(true)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        if recorderState.recording != nil {
            recorderState.recording = nil
            onHotkeyRecordingChanged?(false)
        }
        onVisibilityChanged?(false)
    }

    private func chooseAutoSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.autoSaveFolderURL
        if panel.runModal() == .OK, let url = panel.url {
            settings.autoSaveFolderPath = url.path
            autoSaveStore.reloadRecentsFromDisk()
        }
    }
}
