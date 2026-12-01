import AppKit
import CoreGraphics
import Foundation
import SnipCore
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let selfTestOutputDir: URL?
    private let settings = SettingsStore()
    private lazy var autoSaveStore = AutoSaveStore(settings: settings)
    private let captureEngine = CaptureEngine()
    private let hotkeyManager = HotkeyManager()
    private let delayTimer = DelayTimerController()
    private let overlayController = OverlayController()
    private lazy var scrollingController = ScrollingCaptureController(captureEngine: captureEngine)
    private let clipboardService = ClipboardService()
    private let toastController = ThumbnailToastController()
    private let ocrService = TextRecognitionService()
    private let pinnedManager = PinnedWindowManager()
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
    private lazy var libraryController = LibraryWindowController(autoSaveStore: autoSaveStore)

    private struct CompositeRequest {
        weak var controller: EditorWindowController?
        let direction: ImageTransforms.CompositeDirection
    }

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var captureInFlight = false
    private var activeCountdownSeconds: Int = 0
    private var lastRectangleSelection: (displayID: UInt32, localRect: CGRect)?

    init(selfTestOutputDir: URL?) {
        self.selfTestOutputDir = selfTestOutputDir
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainMenuBuilder.installMainMenu(
            appName: "Snipping Tool",
            onNewSnip: #selector(menuNewSnipFromWindow),
            onNewTab: #selector(menuNewTab),
            onOpenFile: #selector(menuOpenFile),
            onOpenClipboard: #selector(menuOpenClipboard),
            onSaveAs: #selector(menuSaveAs),
            onPin: #selector(menuPinCurrent),
            onCopy: #selector(menuCopy),
            onCopy1x: #selector(menuCopy1x),
            onZoomIn: #selector(menuZoomIn),
            onZoomOut: #selector(menuZoomOut),
            onZoomFit: #selector(menuZoomFit),
            onZoomActual: #selector(menuZoomActual),
            onOpenLibrary: #selector(menuOpenLibrary),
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
        scrollingController.cancel()
        overlayController.dismiss(outcome: nil)
        toastController.dismiss()
        pinnedManager.closeAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !captureEngine.hasScreenRecordingPermission {
            onboardingController.show()
            return true
        }
        // If any Editor window is minimized in the Dock, let macOS restore it rather than starting a snip.
        if let minimized = NSApp.windows.first(where: { $0.isMiniaturized }) {
            minimized.deminiaturize(nil)
            return true
        }
        if !flag {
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
        editorManager.onStartSpecificMode = { [weak self] mode in
            self?.triggerSnip(fromOwnWindow: true, overrideMode: mode)
        }
        editorManager.onOpenSettings = { [weak self] in
            self?.settingsController.show()
        }
        editorManager.onOpenFile = { [weak self] in
            self?.openFileInEditor()
        }
        editorManager.onOpenClipboard = { [weak self] in
            self?.openClipboardInEditor()
        }
        editorManager.onRepeatLastArea = { [weak self] in
            self?.repeatLastAreaCapture()
        }
        editorManager.onOpenLibrary = { [weak self] in
            self?.libraryController.show()
        }
        editorManager.onPinImage = { [weak self] img, scale, date in
            self?.pinImage(img, scaleFactor: scale, createdAt: date)
        }
        editorManager.onAddCapture = { [weak self] ctrl, dir in
            self?.triggerSnip(
                fromOwnWindow: true,
                overrideMode: .rectangle,
                compositeTarget: CompositeRequest(controller: ctrl, direction: dir)
            )
        }
        editorManager.onVisibilityChanged = { [weak self] in
            self?.updateActivationPolicy()
        }

        autoSaveStore.onFileOverwritten = { [weak self] url in
            self?.libraryController.invalidateThumbnail(for: url)
        }

        settingsController.onOpenPermissions = { [weak self] in
            self?.onboardingController.show()
        }
        settingsController.onVisibilityChanged = { [weak self] _ in
            self?.updateActivationPolicy()
        }
        settingsController.onHotkeyRecordingChanged = { [weak self] isRecording in
            guard let self else { return }
            if isRecording {
                self.hotkeyManager.unregister()
            } else {
                self.registerCurrentHotkey()
            }
        }

        libraryController.onOpenRecent = { [weak self] entry in
            self?.editorManager.openRecent(entry)
        }
        libraryController.onCopyRecent = { [weak self] entry in
            guard let self,
                  let data = try? Data(contentsOf: entry.fileURL),
                  let raw = ImageEncoder.decodeImage(data),
                  let srgb = ImageEncoder.convertToSRGB(raw)
            else { return }
            _ = self.clipboardService.copyImage(srgb, scaleFactor: entry.scaleFactor, downscaleTo1x: self.settings.copyAt1x)
        }
        libraryController.onPinRecent = { [weak self] entry in
            guard let self,
                  let data = try? Data(contentsOf: entry.fileURL),
                  let raw = ImageEncoder.decodeImage(data),
                  let srgb = ImageEncoder.convertToSRGB(raw)
            else { return }
            self.pinImage(srgb, scaleFactor: entry.scaleFactor, createdAt: entry.createdAt)
        }
        libraryController.onOpenFolder = { [weak self] in
            self?.menuOpenScreenshotsFolder()
        }
        libraryController.onVisibilityChanged = { [weak self] _ in
            self?.updateActivationPolicy()
        }
    }

    private func updateActivationPolicy() {
        let shouldBeRegular = editorManager.hasVisibleEditor
            || settingsController.isVisible
            || libraryController.isVisible
        let target: NSApplication.ActivationPolicy = shouldBeRegular ? .regular : .accessory
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
    }

    private func registerCurrentHotkey() {
        let ok = hotkeyManager.register(combo: settings.hotkey) { [weak self] in
            self?.triggerSnip(fromOwnWindow: false)
        }
        if ok {
            settings.hotkeyRegistrationError = nil
        } else {
            settings.hotkeyRegistrationError = "Shortcut \(settings.hotkey.displayString) is unavailable or reserved by macOS. Pick another shortcut."
        }
        statusItem?.button?.toolTip = "Click to snip (\(settings.hotkey.displayString)) · Right-click for menu"
    }

    // MARK: - Status Bar (Left-Click = Snip, Right-Click = Menu)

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
        menu.autoenablesItems = false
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
        button.title = countdown > 0 ? " \(countdown)" : ""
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

        if scrollingController.isCapturing {
            let finishScroll = NSMenuItem(title: "Finish Scrolling Capture", action: #selector(menuFinishScrolling), keyEquivalent: "")
            finishScroll.target = self
            menu.addItem(finishScroll)
            menu.addItem(.separator())
        }

        let snipItem = NSMenuItem(
            title: "New Snip (\(settings.hotkey.displayString))",
            action: #selector(menuNewSnipFromStatusBar),
            keyEquivalent: ""
        )
        snipItem.target = self
        menu.addItem(snipItem)

        let scrollItem = NSMenuItem(title: "Scrolling Capture", action: #selector(menuStartScrolling), keyEquivalent: "")
        scrollItem.target = self
        menu.addItem(scrollItem)

        let ocrItem = NSMenuItem(title: "Instant OCR / QR Scan", action: #selector(menuStartOCRQR), keyEquivalent: "")
        ocrItem.target = self
        menu.addItem(ocrItem)

        let repeatItem = NSMenuItem(title: "Repeat Last Area", action: #selector(menuRepeatLastArea), keyEquivalent: "")
        repeatItem.target = self
        repeatItem.isEnabled = (lastRectangleSelection != nil)
        menu.addItem(repeatItem)

        menu.addItem(.separator())

        let openWinItem = NSMenuItem(title: "Open Snipping Tool Window", action: #selector(menuOpenWindow), keyEquivalent: "")
        openWinItem.target = self
        menu.addItem(openWinItem)

        let openClipItem = NSMenuItem(title: "Open from Clipboard", action: #selector(menuOpenClipboard), keyEquivalent: "")
        openClipItem.target = self
        menu.addItem(openClipItem)

        let openFileItem = NSMenuItem(title: "Open Image File…", action: #selector(menuOpenFile), keyEquivalent: "")
        openFileItem.target = self
        menu.addItem(openFileItem)

        let libItem = NSMenuItem(title: "Library Gallery…", action: #selector(menuOpenLibrary), keyEquivalent: "")
        libItem.target = self
        menu.addItem(libItem)

        menu.addItem(.separator())

        // Mode submenu
        let modeMenuItem = NSMenuItem(title: "Default Capture Mode", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        let modes: [(CaptureMode, String)] = [
            (.rectangle, "Rectangle"),
            (.freeform, "Freeform"),
            (.window, "Window"),
            (.fullScreen, "Full Screen"),
            (.scrolling, "Scrolling Capture"),
            (.ocrQR, "Instant OCR / QR"),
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
            for entry in autoSaveStore.recents.prefix(15) {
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

    @objc private func menuStartScrolling() {
        triggerSnip(fromOwnWindow: false, overrideMode: .scrolling)
    }

    @objc private func menuStartOCRQR() {
        triggerSnip(fromOwnWindow: false, overrideMode: .ocrQR)
    }

    @objc private func menuFinishScrolling() {
        scrollingController.finish()
    }

    @objc private func menuRepeatLastArea() {
        repeatLastAreaCapture()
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

    @objc private func menuOpenFile() {
        openFileInEditor()
    }

    @objc private func menuOpenClipboard() {
        openClipboardInEditor()
    }

    @objc private func menuOpenLibrary() {
        libraryController.show()
    }

    @objc private func menuPinCurrent() {
        editorManager.activeController?.pinCurrent()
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
        else { return }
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

    // MARK: - Utilities (Open File, Open Clipboard, Repeat Last Area, Pin)

    private func openFileInEditor() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.directoryURL = settings.autoSaveFolderURL
        if panel.runModal() == .OK, let url = panel.url,
           let data = try? Data(contentsOf: url),
           let raw = ImageEncoder.decodeImage(data),
           let srgb = ImageEncoder.convertToSRGB(raw)
        {
            var scale: CGFloat = 1.0
            if let dpi = ImageEncoder.readImageDPI(data), dpi.dpiWidth > 100 {
                scale = CGFloat((dpi.dpiWidth / 72.0).rounded())
            }
            let doc = SnipDocument(baseImage: srgb, scaleFactor: scale, captureMode: .rectangle)
            editorManager.openDocument(doc, autoSavedURL: url, copiedChangeCount: nil)
        }
    }

    private func openClipboardInEditor() {
        guard let (img, scale) = EditorWindowController.readImageFromGeneralPasteboard() else {
            toastController.showBanner(
                title: "Clipboard is empty",
                subtitle: "Copy an image first, then press ⇧⌘V to open it here.",
                symbol: "doc.on.clipboard",
                displayGeometry: captureEngine.currentDisplayLayout()?.displays.first
            )
            return
        }
        let doc = SnipDocument(baseImage: img, scaleFactor: scale, captureMode: .rectangle)
        editorManager.openDocument(doc, autoSavedURL: nil, copiedChangeCount: nil)
    }

    private func repeatLastAreaCapture() {
        guard let last = lastRectangleSelection else {
            triggerSnip(fromOwnWindow: false, overrideMode: .rectangle)
            return
        }
        guard !captureInFlight, !overlayController.isPresenting, !scrollingController.isCapturing else { return }
        guard captureEngine.hasScreenRecordingPermission else {
            onboardingController.show()
            return
        }
        toastController.dismiss()
        captureInFlight = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.captureInFlight = false }
            do {
                let snapshot = try await self.captureEngine.captureAllDisplays(excludingOwnApp: true)
                guard let frame = snapshot.framesByDisplayID[last.displayID] else { return }
                let pxRect = frame.geometry.displayPixelRect(fromLocalFlippedRect: last.localRect)
                guard let cropped = ImageEncoder.cropAndConvertToSRGB(frame.image, pixelRect: pxRect) else { return }
                let doc = SnipDocument(baseImage: cropped, scaleFactor: frame.geometry.scaleFactor, captureMode: .rectangle)
                await self.handleCapturedDocument(doc, displayGeometry: frame.geometry, openEditorDirectly: false)
            } catch {
                fputs("[SnippingTool] Repeat area failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    private func pinImage(_ image: CGImage, scaleFactor: CGFloat, createdAt: Date) {
        pinnedManager.pin(
            image: image,
            scaleFactor: scaleFactor,
            createdAt: createdAt,
            onCopy: { [weak self] img, scale, downscale1x in
                _ = self?.clipboardService.copyImage(img, scaleFactor: scale, downscaleTo1x: downscale1x)
            },
            onEdit: { [weak self] doc in
                self?.editorManager.openDocument(doc, autoSavedURL: nil, copiedChangeCount: nil)
            }
        )
    }

    // MARK: - Core Snip Loop

    private func triggerSnip(
        fromOwnWindow: Bool,
        overrideMode: CaptureMode? = nil,
        compositeTarget: CompositeRequest? = nil
    ) {
        if overlayController.isPresenting {
            overlayController.dismiss(outcome: .cancelled)
            return
        }
        if scrollingController.isCapturing {
            scrollingController.finish()
            return
        }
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

        // NOTE: Do NOT call NSApp.hide(nil) — ScreenCaptureKit already excludes our own app windows
        // (`excludingOwnApp: true`), so skipping hide avoids leaving the Editor/Settings/Pins hidden
        // after cancel/error/OCR and cuts 220 ms of capture latency.

        let delay = settings.delaySeconds
        if delay > 0 && compositeTarget == nil {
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
                    self?.executeFreezeAndCapture(
                        openEditorDirectly: fromOwnWindow,
                        overrideMode: overrideMode,
                        compositeTarget: compositeTarget
                    )
                }
            )
        } else {
            executeFreezeAndCapture(
                openEditorDirectly: fromOwnWindow,
                overrideMode: overrideMode,
                compositeTarget: compositeTarget
            )
        }
    }

    private func executeFreezeAndCapture(
        openEditorDirectly: Bool,
        overrideMode: CaptureMode?,
        compositeTarget: CompositeRequest?
    ) {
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

            let initialMode = overrideMode ?? self.settings.lastCaptureMode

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
                        // Persist core interactive modes only when not an override, and never trap
                        // future hotkeys in one-shot modes (`fullScreen`/`scrolling`/`ocrQR`).
                        if overrideMode == nil && compositeTarget == nil {
                            switch newMode {
                            case .rectangle, .freeform, .window:
                                self?.settings.lastCaptureMode = newMode
                            case .fullScreen, .scrolling, .ocrQR:
                                break
                            }
                        }
                        if newMode == .window {
                            Task { @MainActor [weak self] in
                                await self?.captureEngine.refreshWindowsForIsolatedCapture()
                            }
                        }
                    },
                    completion: { [weak self] outcome in
                        guard let self else { return }
                        Task { @MainActor in
                            await self.handleOverlayOutcome(
                                outcome,
                                openEditorDirectly: openEditorDirectly,
                                compositeTarget: compositeTarget
                            )
                        }
                    }
                )
            } catch {
                fputs("[SnippingTool] Capture failed: \(error.localizedDescription)\n", stderr)
                self.toastController.showBanner(
                    title: "Capture failed",
                    subtitle: error.localizedDescription,
                    symbol: "exclamationmark.triangle",
                    displayGeometry: self.captureEngine.currentDisplayLayout()?.displays.first
                )
            }
        }
    }

    private func handleOverlayOutcome(
        _ outcome: OverlayOutcome,
        openEditorDirectly: Bool,
        compositeTarget: CompositeRequest?
    ) async {
        // Handle "Add Capture / Side-by-Side" bound specifically to this accepted capture request.
        if let compositeReq = compositeTarget {
            guard let controller = compositeReq.controller else { return }
            switch outcome {
            case .captured(let image, let scale, _, _, _):
                controller.appendCompositeImage(image, additionScale: scale, direction: compositeReq.direction)
                controller.showEmptyOrCurrent()
            case .capturedFrozenWindow(let candidate, let frozenCrop, let scale, _):
                let refined = await captureEngine.refineWindowCropCorners(windowID: candidate.windowID, frozenCrop: frozenCrop, timeoutMs: 250)
                controller.appendCompositeImage(refined, additionScale: scale, direction: compositeReq.direction)
                controller.showEmptyOrCurrent()
            case .requestedIsolatedWindow(let candidate, _, let scale, let geom):
                do {
                    let isolated = try await captureEngine.captureIsolatedWindow(windowID: candidate.windowID)
                    controller.appendCompositeImage(isolated, additionScale: scale, direction: compositeReq.direction)
                    controller.showEmptyOrCurrent()
                } catch {
                    toastController.showBanner(
                        title: "Isolated window capture failed",
                        subtitle: "The target window could not be isolated cleanly.",
                        symbol: "exclamationmark.triangle",
                        displayGeometry: geom
                    )
                    controller.showEmptyOrCurrent()
                }
            default:
                controller.showEmptyOrCurrent()
            }
            return
        }

        switch outcome {
        case .cancelled:
            fputs("[SnippingTool] Snip cancelled\n", stderr)

        case .captured(let image, let scale, let mode, let geom, let localRect):
            if mode == .rectangle, let localRect {
                lastRectangleSelection = (geom.displayID, localRect)
            }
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

        case .requestedIsolatedWindow(let candidate, _, let scale, let geom):
            // Never silently export an occluded display crop when the user explicitly asked for isolated capture.
            do {
                let finalImage = try await captureEngine.captureIsolatedWindow(windowID: candidate.windowID)
                let doc = SnipDocument(baseImage: finalImage, scaleFactor: scale, captureMode: .window)
                await handleCapturedDocument(doc, displayGeometry: geom, openEditorDirectly: openEditorDirectly)
            } catch {
                fputs("[SnippingTool] Isolated window capture failed: \(error.localizedDescription)\n", stderr)
                toastController.showBanner(
                    title: "Isolated window capture failed",
                    subtitle: "Window could not be captured cleanly (⌥-click for frozen crop).",
                    symbol: "exclamationmark.triangle",
                    displayGeometry: geom
                )
            }

        case .scrollingSelected(let geom, let localRect, let initialCrop):
            scrollingController.start(display: geom, localFlippedRect: localRect, initialCrop: initialCrop) { [weak self] stitched, display in
                guard let self, let stitched, let display else { return }
                Task { @MainActor in
                    let doc = SnipDocument(baseImage: stitched, scaleFactor: display.scaleFactor, captureMode: .scrolling)
                    await self.handleCapturedDocument(doc, displayGeometry: display, openEditorDirectly: openEditorDirectly)
                }
            }

        case .ocrQRSelected(let image, let geom):
            await performInstantOCRorQR(on: image, displayGeometry: geom)
        }
    }

    private func performInstantOCRorQR(on image: CGImage, displayGeometry: DisplayGeometry) async {
        do {
            let (text, isQR) = try await ocrService.extractTextOrQR(
                from: image,
                removeLineBreaks: settings.ocrRemoveLineBreaks
            )
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            toastController.showBanner(
                title: isQR ? "QR Code copied to clipboard" : "Text copied to clipboard",
                subtitle: text.replacingOccurrences(of: "\n", with: " "),
                symbol: isQR ? "qrcode.viewfinder" : "text.viewfinder",
                displayGeometry: displayGeometry
            )
        } catch {
            toastController.showBanner(
                title: "No text or QR found",
                subtitle: error.localizedDescription,
                symbol: "text.viewfinder",
                displayGeometry: displayGeometry
            )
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
            if receipt.writeSucceeded {
                copiedChangeCount = receipt.changeCount
            }
            Task { @MainActor in
                let ms = await receipt.encodeCompletion.value
                fputs(String(format: "[SnippingTool] Clipboard PNG ready in %.1f ms (1x=%@)\n", ms, copiedAt1x ? "yes" : "no"), stderr)
            }
        }

        // Reserve destination path synchronously & encode/write on background queue so UI opens immediately.
        let autoSavedURL = autoSaveStore.reserveAndAutoSaveInBackground(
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
                onPin: { [weak self] in
                    self?.pinImage(doc.baseImage, scaleFactor: doc.scaleFactor, createdAt: doc.createdAt)
                },
                onCopy1x: { [weak self] in
                    _ = self?.clipboardService.copyImage(
                        doc.baseImage,
                        scaleFactor: doc.scaleFactor,
                        downscaleTo1x: true
                    )
                },
                onOCR: { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.performInstantOCRorQR(on: doc.baseImage, displayGeometry: displayGeometry)
                    }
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
        } else if settings.postHotkeyBehavior == .copyOnly {
            toastController.showBanner(
                title: copiedAt1x ? "Snip copied at 1×" : "Snip copied to clipboard",
                subtitle: "\(doc.baseImage.width) × \(doc.baseImage.height) px",
                symbol: "checkmark.circle.fill",
                displayGeometry: displayGeometry
            )
        }
    }
}
