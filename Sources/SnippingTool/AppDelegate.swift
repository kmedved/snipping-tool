import AppKit
import CoreGraphics
import Foundation
import SnipCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let selfTestOutputDir: URL?
    private let captureEngine = CaptureEngine()
    private let hotkeyManager = HotkeyManager()
    private let overlayController = OverlayController()
    private let clipboardService = ClipboardService()
    private let onboardingController = OnboardingWindowController()
    private var statusItem: NSStatusItem?
    private var captureInFlight = false

    init(selfTestOutputDir: URL?) {
        self.selfTestOutputDir = selfTestOutputDir
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainMenuBuilder.installMainMenu(appName: "Snipping Tool")

        if let selfTestOutputDir {
            // Self-test skips hotkey, status item, and login item so it never collides with a running instance.
            let runner = SelfTestRunner(outDir: selfTestOutputDir)
            Task { @MainActor in
                await runner.run()
            }
            return
        }

        setupStatusItem()
        hotkeyManager.register(combo: .defaultSnip) { [weak self] in
            self?.triggerSnip(fromOwnWindow: false)
        }

        if captureEngine.hasScreenRecordingPermission {
            Task { @MainActor in
                await captureEngine.warmUpIfAuthorized()
            }
        } else {
            onboardingController.show()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager.unregister()
        overlayController.dismiss(outcome: nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !captureEngine.hasScreenRecordingPermission {
            onboardingController.show()
        } else if !flag {
            triggerSnip(fromOwnWindow: false)
        }
        return true
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: "Snipping Tool")
        }

        let menu = NSMenu()
        let snipItem = NSMenuItem(title: "New Snip", action: #selector(menuNewSnip), keyEquivalent: "2")
        snipItem.keyEquivalentModifierMask = [.command, .shift]
        snipItem.target = self
        menu.addItem(snipItem)

        menu.addItem(.separator())

        let permItem = NSMenuItem(title: "Permissions & Setup…", action: #selector(menuShowOnboarding), keyEquivalent: "")
        permItem.target = self
        menu.addItem(permItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Snipping Tool", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    @objc private func menuNewSnip() {
        triggerSnip(fromOwnWindow: false)
    }

    @objc private func menuShowOnboarding() {
        onboardingController.show()
    }

    func triggerSnip(fromOwnWindow: Bool) {
        if overlayController.isPresenting {
            overlayController.dismiss(outcome: .cancelled)
            return
        }
        guard !captureInFlight else { return }

        guard captureEngine.hasScreenRecordingPermission else {
            onboardingController.show()
            return
        }

        captureInFlight = true
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated,
            reason: "Screen capture freeze"
        )

        Task { @MainActor [weak self] in
            guard let self else {
                ProcessInfo.processInfo.endActivity(activity)
                return
            }
            defer {
                self.captureInFlight = false
                ProcessInfo.processInfo.endActivity(activity)
            }

            if fromOwnWindow {
                NSApp.hide(nil)
                try? await Task.sleep(for: .milliseconds(200))
            }

            do {
                let snapshot = try await self.captureEngine.captureAllDisplays(excludingOwnApp: true)
                self.overlayController.present(snapshot: snapshot) { [weak self] outcome in
                    guard let self else { return }
                    switch outcome {
                    case .cancelled:
                        fputs("[SnippingTool] Snip cancelled\n", stderr)
                    case .captured(let image, let scale, _, _):
                        let copyStart = CFAbsoluteTimeGetCurrent()
                        let receipt = self.clipboardService.copyImage(image, scaleFactor: scale, downscaleTo1x: false)
                        let declareMs = (CFAbsoluteTimeGetCurrent() - copyStart) * 1000.0
                        fputs(
                            String(
                                format: "[SnippingTool] Captured %dx%d @ %.1fx; pasteboard declared in %.1f ms (changeCount=%d)\n",
                                image.width,
                                image.height,
                                scale,
                                declareMs,
                                receipt.changeCount
                            ),
                            stderr
                        )
                        Task { @MainActor in
                            let encMs = await receipt.encodeCompletion.value
                            fputs(String(format: "[SnippingTool] Background PNG encode finished in %.1f ms\n", encMs), stderr)
                        }
                    }
                }
            } catch {
                fputs("[SnippingTool] Capture failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }
}
