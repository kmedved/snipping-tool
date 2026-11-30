import AppKit
import CoreGraphics
import Observation
import SwiftUI

@Observable
final class OnboardingState {
    var hasPermission: Bool = CGPreflightScreenCaptureAccess()

    func refresh() {
        hasPermission = CGPreflightScreenCaptureAccess()
    }
}

struct OnboardingContentView: View {
    let state: OnboardingState
    let onOpenSettings: () -> Void
    let onRequestPermission: () -> Void
    let onRelaunch: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: state.hasPermission ? "checkmark.shield.fill" : "scissors")
                    .font(.system(size: 32))
                    .foregroundStyle(state.hasPermission ? .green : .accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Snipping Tool Setup")
                        .font(.title2.weight(.semibold))
                    Text(state.hasPermission
                         ? "Screen Recording permission is active."
                         : "Screen Recording permission is required to freeze and capture your screen.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Label("1. Click \"Open Screen Recording Settings\" below.", systemImage: "1.circle")
                Label("2. Enable \"Snipping Tool\" in Privacy & Security → Screen & System Audio Recording.", systemImage: "2.circle")
                Label("3. Click \"Relaunch\" once enabled so macOS applies the grant.", systemImage: "3.circle")
            }
            .font(.callout)

            HStack {
                Button("Refresh Status") {
                    state.refresh()
                }
                Spacer()
                if state.hasPermission {
                    Button("Continue") { onClose() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Request Access") {
                        onRequestPermission()
                        state.refresh()
                    }
                    Button("Open Screen Recording Settings") {
                        onOpenSettings()
                    }
                    .keyboardShortcut(.defaultAction)
                    Button("Relaunch") {
                        onRelaunch()
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}

final class OnboardingWindowController {
    private var window: NSWindow?
    private let state = OnboardingState()

    func show() {
        state.refresh()
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let contentView = OnboardingContentView(
            state: state,
            onOpenSettings: {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            },
            onRequestPermission: {
                _ = CGRequestScreenCaptureAccess()
            },
            onRelaunch: {
                Self.relaunchSelf()
            },
            onClose: { [weak self] in
                self?.close()
            }
        )

        let hosting = NSHostingView(rootView: contentView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Snipping Tool — Permissions"
        win.contentView = hosting
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }

    func close() {
        window?.close()
        window = nil
    }

    static func relaunchSelf() {
        let bundlePath = Bundle.main.bundlePath
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", bundlePath]
        try? process.run()
        NSApp.terminate(nil)
    }
}
