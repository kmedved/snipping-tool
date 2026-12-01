import AppKit
import Carbon.HIToolbox
import Foundation
import Observation
import SnipCore
import SwiftUI

@Observable
final class HotkeyRecorderState {
    var isRecording: Bool = false
    var validationMessage: String?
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
    let settings: SettingsStore
    let recorderState: HotkeyRecorderState
    let onRecordingChanged: (Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 150, height: 26))
        let captureView = HotkeyCaptureNSView(frame: container.bounds)
        captureView.autoresizingMask = [.width, .height]
        captureView.onRecord = { combo in
            recorderState.validationMessage = nil
            recorderState.isRecording = false
            onRecordingChanged(false)
            settings.hotkey = combo
        }
        captureView.onCancel = {
            recorderState.isRecording = false
            onRecordingChanged(false)
        }
        captureView.onInvalid = { msg in
            recorderState.validationMessage = msg
        }

        let button = NSButton(frame: container.bounds)
        button.autoresizingMask = [.width, .height]
        button.bezelStyle = .rounded
        button.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        let action = ClosureAction {
            recorderState.validationMessage = nil
            recorderState.isRecording.toggle()
            onRecordingChanged(recorderState.isRecording)
            if recorderState.isRecording {
                captureView.window?.makeFirstResponder(captureView)
            }
        }
        button.target = action
        button.action = #selector(ClosureAction.invoke)
        objc_setAssociatedObject(button, "action", action, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        button.identifier = NSUserInterfaceItemIdentifier("hotkeyBtn")

        container.addSubview(captureView)
        container.addSubview(button)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let button = nsView.subviews.compactMap({ $0 as? NSButton }).first {
            button.title = recorderState.isRecording ? "Press shortcut…" : settings.hotkey.displayString
        }
        if recorderState.isRecording, let capture = nsView.subviews.first(where: { $0 is HotkeyCaptureNSView }) {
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
        VStack(alignment: .leading, spacing: 18) {
            // Shortcut section
            VStack(alignment: .leading, spacing: 8) {
                Text("Capture Shortcut")
                    .font(.headline)
                HStack(spacing: 10) {
                    Text("Global Snip Hotkey:")
                    HotkeyRecorderButton(
                        settings: settings,
                        recorderState: recorderState,
                        onRecordingChanged: onRecordingChanged
                    )
                    .frame(width: 150, height: 26)
                    Button("Reset (⌘⇧2)") {
                        recorderState.isRecording = false
                        onRecordingChanged(false)
                        recorderState.validationMessage = nil
                        settings.hotkey = .defaultSnip
                    }
                    .controlSize(.small)
                }
                if let msg = recorderState.validationMessage ?? settings.hotkeyRegistrationError {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    Text("Tip: F13 maps to Print Screen on PC keyboards. Avoid ⌘⇧S (Save As).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            // Post-snip & Clipboard
            VStack(alignment: .leading, spacing: 10) {
                Text("After a Hotkey Snip")
                    .font(.headline)

                Picker("Action:", selection: Binding(
                    get: { settings.postHotkeyBehavior },
                    set: { settings.postHotkeyBehavior = $0 }
                )) {
                    ForEach(PostHotkeyBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                }
                .pickerStyle(.radioGroup)

                Toggle("Automatically copy snip to clipboard", isOn: Binding(
                    get: { settings.autoCopyOnCapture },
                    set: { settings.autoCopyOnCapture = $0 }
                ))

                Toggle("Copy at 1× logical scale (prevents 2× oversized pastes in Slack, Chrome & Docs)", isOn: Binding(
                    get: { settings.copyAt1x },
                    set: { settings.copyAt1x = $0 }
                ))

                Toggle("Window mode captures isolated clean window by default (⌥-click toggles frozen crop)", isOn: Binding(
                    get: { settings.windowCaptureIsolatedDefault },
                    set: { settings.windowCaptureIsolatedDefault = $0 }
                ))

                Toggle("Press Esc in Editor to copy and close window (Shottr-style)", isOn: Binding(
                    get: { settings.escCopiesAndClosesEditor },
                    set: { settings.escCopiesAndClosesEditor = $0 }
                ))

                Toggle("Remove single line breaks when copying OCR text", isOn: Binding(
                    get: { settings.ocrRemoveLineBreaks },
                    set: { settings.ocrRemoveLineBreaks = $0 }
                ))
            }

            Divider()

            // Auto-save
            VStack(alignment: .leading, spacing: 8) {
                Text("Auto-Save & Recents")
                    .font(.headline)

                Toggle("Automatically save PNG copies (edits & redactions update the saved file)", isOn: Binding(
                    get: { settings.autoSaveEnabled },
                    set: { settings.autoSaveEnabled = $0 }
                ))

                HStack {
                    Text(settings.autoSaveFolderPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…", action: onChooseFolder)
                        .controlSize(.small)
                    Button("Reveal", action: onRevealFolder)
                        .controlSize(.small)
                }
            }

            Divider()

            // General & Permissions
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
        .padding(22)
        .frame(width: 520)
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
            contentRect: NSRect(x: 0, y: 0, width: max(520, size.width), height: max(460, size.height)),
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
        if recorderState.isRecording {
            recorderState.isRecording = false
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
