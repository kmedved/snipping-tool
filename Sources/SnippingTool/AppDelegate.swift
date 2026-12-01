import AppKit
import CoreGraphics
import Foundation
import SnipCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let selfTestOutputDir: URL?
    private let settings = SettingsStore()
    private lazy var autoSaveStore = AutoSaveStore(settings: settings)
    private let captureEngine = CaptureEngine()
    private let hotkeyManager = HotkeyManager()
    private let delayTimer = DelayTimerController()
    private let overlayController = OverlayController()
    private let clipboardService = ClipboardService()
    private let toastController = ThumbnailToastController()
    private let onboardingController = OnboardingWindowController()
    private lazy var editorManager = EditorWindowManager(
        settings: settings,
        autoSaveStore: autoSaveStore,
        clipboardService: clipboardService
    )
    private lazy var settingsController = SettingsWindowController(
        settings: settings,
        autoSaveStore: autoSaveStore
    )

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var captureInFlight = false
    private var activeCountdownSeconds: Int = 0

    init(selfTestOutputDir: URL?) {
        self.selfTestOutputDir = selfTestOutputDir
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainMenuBuilder.installMainMenu(
            appName: "Snipping Tool",
            onNewSnip: #selector(menuNewSnipFromWindow),
            onNewTab: #selector(menuNewTab),
            onSaveAs: #selector(menuSaveAs),
            onCopy: #selector(menuCopy),
            onCopy1x: #selector(menuCopy1x),
            onZoomIn: #selector(menuZoomIn),
            onZoomOut: #selector(menuZoomOut),
            onZoomFit: #selector(menuZoomFit),
            onZoomActual: #selector(menuZoomActual),
            onOpenSettings: #selector(menuOpenSettings),
            target: self
        )

        if let selfTestOutputDir {
            let runner = SelfTestRunner(outDir: selfTestOutputDir)
            Task { @MainActor in
                await runner.run()
            }
            return
        }

        wireControllers()
        setupStatusItem()
        registerCurrentHotkey()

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
        delayTimer.cancel()
        overlayController.dismiss(outcome: nil)
        toastController.dismiss()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !captureEngine.hasScreenRecordingPermission {
            onboardingController.show()
        } else if !flag {
            // Clicking the Dock icon / opening from Spotlight with no open editor jumps straight into snipping mode.
            triggerSnip(fromOwnWindow: false)
        }
        return true
    }

    private func wireControllers() {
        settings.onHotkeyChanged = { [weak self] _ in
            self?.registerCurrentHotkey()
        }

        editorManager.onRequestNewSnip = { [weak self] in
            self?.triggerSnip(fromOwnWindow: true)
        }
        editorManager.onOpenSettings = { [weak self] in
            self?.settingsController.show()
        }
        editorManager.onVisibilityChanged = { [weak self] in
            self?.updateActivationPolicy()
        }

        settingsController.onOpenPermissions = { [weak self] in
            self?.onboardingController.show()
        }
        settingsController.onVisibilityChanged = { [weak self] _ in
            self?.updateActivationPolicy()
        }
    }

    private func updateActivationPolicy() {
        let shouldBeRegular = editorManager.hasVisibleEditor || settingsController.isVisible
        let target: NSApplication.ActivationPolicy = shouldBeRegular ? .regular : .accessory
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }

    private func registerCurrentHotkey() {
        hotkeyManager.register(combo: settings.hotkey) { [weak self] in
            self?.triggerSnip(fromOwnWindow: false)
        }
        statusItem?.button?.toolTip = "Click to snip (\(settings.hotkey.displayString)) · Right-click for menu"
    }

    // MARK: - Status Bar Menu

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusItemAppearance(button: item.button, countdown: 0)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Click to snip (\(settings.hotkey.displayString)) · Right-click for menu"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem = item
        statusMenu = menu
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isMenuClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
            || (event?.modifierFlags.contains(.option) ?? false)

        if isMenuClick {
            guard let item = statusItem, let menu = statusMenu else { return }
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            triggerSnip(fromOwnWindow: false)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === statusMenu {
            statusItem?.menu = nil
        }
    }

    private func updateStatusItemAppearance(button: NSStatusBarButton?, countdown: Int) {
        guard let button else { return }
        button.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: "Snipping Tool")
        if countdown > 0 {
            button.title = " \(countdown)"
        } else {
            button.title = ""
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if delayTimer.isRunning {
            let cancelItem = NSMenuItem(
                title: "Cancel Timer (\(activeCountdownSeconds)s)…",
                action: #selector(menuCancelTimer),
                keyEquivalent: ""
            )
            cancelItem.target = self
            menu.addItem(cancelItem)
            menu.addItem(.separator())
        }

        let snipItem = NSMenuItem(
            title: "New Snip (\(settings.hotkey.displayString))",
            action: #selector(menuNewSnipFromStatusBar),
            keyEquivalent: ""
        )
        snipItem.target = self
        menu.addItem(snipItem)

        let openWinItem = NSMenuItem(
            title: "Open Snipping Tool Window",
            action: #selector(menuOpenWindow),
            keyEquivalent: ""
        )
        openWinItem.target = self
        menu.addItem(openWinItem)

        menu.addItem(.separator())

        // Mode submenu
        let modeMenuItem = NSMenuItem(title: "Capture Mode", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        let modes: [(CaptureMode, String)] = [
            (.rectangle, "Rectangle"),
            (.freeform, "Freeform"),
            (.window, "Window"),
            (.fullScreen, "Full Screen"),
        ]
        for (mode, label) in modes {
            let mi = NSMenuItem(title: label, action: #selector(menuSelectMode(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = mode.rawValue
            mi.state = (settings.lastCaptureMode == mode) ? .on : .off
            modeMenu.addItem(mi)
        }
        modeMenuItem.submenu = modeMenu
        menu.addItem(modeMenuItem)

        // Delay submenu
        let delayMenuItem = NSMenuItem(
            title: settings.delaySeconds == 0 ? "Delay: None" : "Delay: \(settings.delaySeconds)s",
            action: nil,
            keyEquivalent: ""
        )
        let delayMenu = NSMenu()
        for sec in SettingsStore.allowedDelays {
            let label = sec == 0 ? "No Delay" : "\(sec) Seconds"
            let mi = NSMenuItem(title: label, action: #selector(menuSelectDelay(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = sec
            mi.state = (settings.delaySeconds == sec) ? .on : .off
            delayMenu.addItem(mi)
        }
        delayMenuItem.submenu = delayMenu
        menu.addItem(delayMenuItem)

        // Recents submenu
        let recentsItem = NSMenuItem(title: "Recent Snips", action: nil, keyEquivalent: "")
        let recentsMenu = NSMenu()
        if autoSaveStore.recents.isEmpty {
            let empty = NSMenuItem(title: "No Recent Snips", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentsMenu.addItem(empty)
        } else {
            for entry in autoSaveStore.recents {
                let title = entry.pixelWidth > 0
                    ? "\(entry.displayName)  (\(entry.pixelWidth)×\(entry.pixelHeight))"
                    : entry.displayName
                let mi = NSMenuItem(title: title, action: #selector(menuOpenRecent(_:)), keyEquivalent: "")
                mi.target = self
                mi.representedObject = entry.fileURL
                recentsMenu.addItem(mi)
            }
            recentsMenu.addItem(.separator())
            let folderItem = NSMenuItem(title: "Open Screenshots Folder…", action: #selector(menuOpenScreenshotsFolder), keyEquivalent: "")
            folderItem.target = self
            recentsMenu.addItem(folderItem)
        }
        recentsItem.submenu = recentsMenu
        menu.addItem(recentsItem)

        menu.addItem(.separator())

        let copy1xItem = NSMenuItem(
            title: "Copy at 1× Scale (Slack / Web)",
            action: #selector(menuToggleCopy1x),
            keyEquivalent: ""
        )
        copy1xItem.target = self
        copy1xItem.state = settings.copyAt1x ? .on : .off
        menu.addItem(copy1xItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        if !captureEngine.hasScreenRecordingPermission {
            let permItem = NSMenuItem(title: "Permissions & Setup…", action: #selector(menuShowOnboarding), keyEquivalent: "")
            permItem.target = self
            menu.addItem(permItem)
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Snipping Tool", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions

    @objc private func menuNewSnipFromStatusBar() {
        triggerSnip(fromOwnWindow: false)
    }

    @objc private func menuNewSnipFromWindow() {
        triggerSnip(fromOwnWindow: true)
    }

    @objc private func menuCancelTimer() {
        delayTimer.cancel()
        activeCountdownSeconds = 0
        updateStatusItemAppearance(button: statusItem?.button, countdown: 0)
    }

    @objc private func menuNewTab() {
        editorManager.openNewTab()
    }

    @objc private func menuOpenWindow() {
        editorManager.showEmptyOrCurrent()
    }

    @objc private func menuSelectMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = CaptureMode(rawValue: raw) {
            settings.lastCaptureMode = mode
        }
    }

    @objc private func menuSelectDelay(_ sender: NSMenuItem) {
        settings.delaySeconds = sender.tag
    }

    @objc private func menuOpenRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              let entry = autoSaveStore.recents.first(where: { $0.fileURL == url })
        else {
            return
        }
        editorManager.openRecent(entry)
    }

    @objc private func menuOpenScreenshotsFolder() {
        let url = settings.autoSaveFolderURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc private func menuToggleCopy1x() {
        settings.copyAt1x.toggle()
    }

    @objc private func menuOpenSettings() {
        settingsController.show()
    }

    @objc private func menuShowOnboarding() {
        onboardingController.show()
    }

    @objc private func menuSaveAs() {
        editorManager.activeController?.saveCurrentAs()
    }

    @objc private func menuCopy() {
        // When editing text or in interactive Live Text mode, let the focused responder copy text.
        if editorManager.activeController?.state.activeTool == .liveText {
            if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) {
                return
            }
        }
        if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
            NSApp.sendAction(#selector(NSText.copy(_:)), to: responder, from: nil)
            return
        }
        editorManager.activeController?.copyCurrent(downscaleTo1x: settings.copyAt1x)
    }

    @objc private func menuCopy1x() {
        editorManager.activeController?.copyCurrent(downscaleTo1x: true)
    }

    @objc private func menuZoomIn() {
        editorManager.activeController?.zoomIn()
    }

    @objc private func menuZoomOut() {
        editorManager.activeController?.zoomOut()
    }

    @objc private func menuZoomFit() {
        editorManager.activeController?.zoomToFit()
    }

    @objc private func menuZoomActual() {
        editorManager.activeController?.zoomActualSize()
    }

    // MARK: - Core Snip Loop

    func triggerSnip(fromOwnWindow: Bool) {
        // Pressing hotkey while overlay is active cancels the overlay.
        if overlayController.isPresenting {
            overlayController.dismiss(outcome: .cancelled)
            return
        }
        // Pressing hotkey while delay timer is running cancels the countdown.
        if delayTimer.isRunning {
            menuCancelTimer()
            return
        }
        guard !captureInFlight else { return }

        guard captureEngine.hasScreenRecordingPermission else {
            onboardingController.show()
            return
        }

        toastController.dismiss()

        if fromOwnWindow {
            NSApp.hide(nil)
        }

        let delay = settings.delaySeconds
        if delay > 0 {
            delayTimer.start(
                seconds: delay,
                hotkeyLabel: settings.hotkey.displayString,
                onTick: { [weak self] remaining in
                    self?.activeCountdownSeconds = remaining
                    self?.updateStatusItemAppearance(button: self?.statusItem?.button, countdown: remaining)
                },
                onCancel: { [weak self] in
                    self?.activeCountdownSeconds = 0
                    self?.updateStatusItemAppearance(button: self?.statusItem?.button, countdown: 0)
                },
                onComplete: { [weak self] in
                    self?.activeCountdownSeconds = 0
                    self?.updateStatusItemAppearance(button: self?.statusItem?.button, countdown: 0)
                    self?.executeFreezeAndCapture(openEditorDirectly: fromOwnWindow, waitedForHide: true)
                }
            )
        } else {
            executeFreezeAndCapture(openEditorDirectly: fromOwnWindow, waitedForHide: !fromOwnWindow)
        }
    }

    private func executeFreezeAndCapture(openEditorDirectly: Bool, waitedForHide: Bool) {
        guard !captureInFlight else { return }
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

            if !waitedForHide {
                // Allow previously active app to redraw active window titlebars after NSApp.hide.
                try? await Task.sleep(for: .milliseconds(220))
            }

            let initialMode = self.settings.lastCaptureMode

            // Full Screen mode pre-selected: capture cursor's display immediately with zero overlay flash.
            if initialMode == .fullScreen {
                do {
                    let (image, geom) = try await self.captureEngine.captureCursorDisplay(excludingOwnApp: true)
                    let doc = SnipDocument(baseImage: image, scaleFactor: geom.scaleFactor, captureMode: .fullScreen)
                    await self.handleCapturedDocument(
                        doc,
                        displayGeometry: geom,
                        openEditorDirectly: openEditorDirectly
                    )
                } catch {
                    fputs("[SnippingTool] Full-screen capture failed: \(error.localizedDescription)\n", stderr)
                }
                return
            }

            if initialMode == .window {
                Task { @MainActor [weak self] in
                    await self?.captureEngine.refreshWindowsForIsolatedCapture()
                }
            }

            do {
                let snapshot = try await self.captureEngine.captureAllDisplays(excludingOwnApp: true)
                self.overlayController.present(
                    snapshot: snapshot,
                    initialMode: initialMode,
                    windowCaptureIsolatedDefault: self.settings.windowCaptureIsolatedDefault,
                    onModeChanged: { [weak self] newMode in
                        self?.settings.lastCaptureMode = newMode
                        if newMode == .window {
                            Task { @MainActor [weak self] in
                                await self?.captureEngine.refreshWindowsForIsolatedCapture()
                            }
                        }
                    },
                    completion: { [weak self] outcome in
                        guard let self else { return }
                        Task { @MainActor in
                            await self.handleOverlayOutcome(outcome, openEditorDirectly: openEditorDirectly)
                        }
                    }
                )
            } catch {
                fputs("[SnippingTool] Capture failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    private func handleOverlayOutcome(_ outcome: OverlayOutcome, openEditorDirectly: Bool) async {
        switch outcome {
        case .cancelled:
            fputs("[SnippingTool] Snip cancelled\n", stderr)

        case .captured(let image, let scale, let mode, let geom):
            let doc = SnipDocument(baseImage: image, scaleFactor: scale, captureMode: mode)
            await handleCapturedDocument(doc, displayGeometry: geom, openEditorDirectly: openEditorDirectly)

        case .capturedFrozenWindow(let candidate, let frozenCrop, let scale, let geom):
            let refined = await captureEngine.refineWindowCropCorners(
                windowID: candidate.windowID,
                frozenCrop: frozenCrop,
                timeoutMs: 250
            )
            let doc = SnipDocument(baseImage: refined, scaleFactor: scale, captureMode: .window)
            await handleCapturedDocument(doc, displayGeometry: geom, openEditorDirectly: openEditorDirectly)

        case .requestedIsolatedWindow(let candidate, let fallbackImage, let scale, let geom):
            let finalImage: CGImage
            do {
                finalImage = try await captureEngine.captureIsolatedWindow(windowID: candidate.windowID)
            } catch {
                fputs("[SnippingTool] Isolated window capture fell back to frozen crop: \(error.localizedDescription)\n", stderr)
                finalImage = fallbackImage
            }
            let doc = SnipDocument(baseImage: finalImage, scaleFactor: scale, captureMode: .window)
            await handleCapturedDocument(doc, displayGeometry: geom, openEditorDirectly: openEditorDirectly)
        }
    }

    private func handleCapturedDocument(
        _ doc: SnipDocument,
        displayGeometry: DisplayGeometry,
        openEditorDirectly: Bool
    ) async {
        var copiedChangeCount: Int?
        let copiedAt1x = settings.copyAt1x
        if settings.autoCopyOnCapture {
            let receipt = clipboardService.copyImage(
                doc.baseImage,
                scaleFactor: doc.scaleFactor,
                downscaleTo1x: copiedAt1x
            )
            copiedChangeCount = receipt.changeCount
            Task { @MainActor in
                let ms = await receipt.encodeCompletion.value
                fputs(String(format: "[SnippingTool] Clipboard PNG ready in %.1f ms (1x=%@)\n", ms, copiedAt1x ? "yes" : "no"), stderr)
            }
        }

        let autoSavedURL = await autoSaveStore.autoSaveIfEnabled(
            image: doc.baseImage,
            scaleFactor: doc.scaleFactor,
            createdAt: doc.createdAt
        )

        if openEditorDirectly || settings.postHotkeyBehavior == .openEditor {
            editorManager.openDocument(doc, autoSavedURL: autoSavedURL, copiedChangeCount: copiedChangeCount)
        } else if settings.postHotkeyBehavior == .toast {
            toastController.show(
                document: doc,
                copiedToClipboard: copiedChangeCount != nil,
                copiedAt1x: copiedAt1x,
                displayGeometry: displayGeometry,
                onOpenEditor: { [weak self] in
                    self?.editorManager.openDocument(
                        doc,
                        autoSavedURL: autoSavedURL,
                        copiedChangeCount: copiedChangeCount
                    )
                },
                onCopy1x: { [weak self] in
                    _ = self?.clipboardService.copyImage(
                        doc.baseImage,
                        scaleFactor: doc.scaleFactor,
                        downscaleTo1x: true
                    )
                },
                onSaveAs: { [weak self] in
                    _ = self?.autoSaveStore.presentSaveAsPanel(
                        for: doc.baseImage,
                        scaleFactor: doc.scaleFactor,
                        suggestedDate: doc.createdAt,
                        attachedTo: nil
                    )
                }
            )
        }
    }
}
