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
    private var isCollecting = false
    private var collected: [URL] = []
    private var isReady = false
    private var pendingURLs: [URL] = []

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
            onDuplicate: #selector(menuDuplicate),
            onBringForward: #selector(menuBringForward),
            onSendBackward: #selector(menuSendBackward),
            onRotateLeft: #selector(menuRotateLeft),
            onRotateRight: #selector(menuRotateRight),
            onFlipHorizontal: #selector(menuFlipHorizontal),
            onFlipVertical: #selector(menuFlipVertical),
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
        registerHotkeys()
        autoSaveStore.pruneEditableSnips()

        if captureEngine.hasScreenRecordingPermission {
            Task { @MainActor in
                await captureEngine.warmUpIfAuthorized()
                prewarmOverlay()
            }
        } else {
            onboardingController.show()
        }

        isReady = true
        let urls = pendingURLs
        pendingURLs = []
        handle(urls)
    }

    private func prewarmOverlay() {
        if let layout = captureEngine.currentDisplayLayout() { overlayController.prewarm(layout: layout) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        editorManager.confirmDiscardingUnsavedEdits() ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Edits, and redactions above all, must reach the saved file before the process goes away.
        editorManager.flushPendingEdits()
        autoSaveStore.waitForPendingWrites()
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
        settings.onHotkeysChanged = { [weak self] in
            self?.registerHotkeys()
        }
        captureEngine.onDisplaysChanged = { [weak self] in
            self?.prewarmOverlay()
        }
        overlayController.onAidsChanged = { [weak self] loupe, guides in
            self?.settings.overlayLoupe = loupe
            self?.settings.overlayGuides = guides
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
        editorManager.onCopyPath = { [weak self] url in
            self?.copyPath(of: url)
        }
        editorManager.onRunCommand = { [weak self] doc, image in
            self?.runSnipCommand(on: image, scaleFactor: doc.scaleFactor, displayGeometry: nil)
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
            self?.editorManager.fileWasOverwritten(url)
        }
        autoSaveStore.onFileReplaced = { [weak self] url in
            self?.editorManager.savedSnipWasReplaced(url)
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
                self.registerHotkeys()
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
        libraryController.onCopyPath = { [weak self] entry in
            self?.copyPath(of: entry.fileURL)
        }
        libraryController.onCollect = { [weak self] entry in
            self?.collect(entry.fileURL, displayGeometry: nil)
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

    private func registerHotkeys() {
        settings.refusedHotkeys = hotkeyManager.register(settings.allHotkeys) { [weak self] action in
            self?.perform(action)
        }
        statusItem?.button?.toolTip = "Click to snip (\(settings.hotkey.displayString)) · Right-click for menu"
    }

    private func perform(_ action: HotkeyAction) {
        switch action {
        case .snip: triggerSnip(fromOwnWindow: false)
        case .repeatArea: repeatLastAreaCapture()
        case .fullScreen: captureCurrentDisplay()
        case .textScan: triggerSnip(fromOwnWindow: false, overrideMode: .ocrQR)
        case .scrolling: triggerSnip(fromOwnWindow: false, overrideMode: .scrolling)
        case .quickCopy: triggerSnip(fromOwnWindow: false, action: .copy)
        case .quickSave: triggerSnip(fromOwnWindow: false, action: .save)
        case .collect: isCollecting ? copyCollection() : startCollecting()
        }
    }

    // MARK: - snip:// Links & Files Opened From Finder

    func application(_ application: NSApplication, open urls: [URL]) {
        // Links that launch the app arrive before it has finished starting.
        if isReady { handle(urls) } else { pendingURLs += urls }
    }

    /// `snip://capture?mode=window&then=copy`, `snip://repeat`, `snip://display`, `snip://collect`,
    /// `snip://library`, `snip://open?path=/…`. Links can start things but never supply a command to run.
    private func handle(_ urls: [URL]) {
        for url in urls {
            if url.isFileURL {
                openImageFile(url)
                continue
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            switch url.host()?.lowercased() {
            case "capture", nil, "":
                let mode: CaptureMode?
                switch value("mode")?.lowercased() {
                case "rectangle", "area", "region": mode = .rectangle
                case "window": mode = .window
                case "freeform": mode = .freeform
                case "fullscreen": mode = .fullScreen
                case "scrolling": mode = .scrolling
                case "text", "ocr", "qr": mode = .ocrQR
                default: mode = nil
                }
                let action: SnipAction
                switch value("then")?.lowercased() {
                case "copy": action = .copy
                case "save": action = .save
                case "edit": action = .edit
                case "pin": action = .pin
                default: action = .standard
                }
                triggerSnip(fromOwnWindow: false, overrideMode: mode, action: action)
            case "repeat": repeatLastAreaCapture()
            case "display": captureCurrentDisplay()
            case "collect": perform(.collect)
            case "library": libraryController.show()
            case "open":
                if let path = value("path") { openImageFile(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)) }
            default:
                fputs("[SnippingTool] Ignoring unknown link \(url)\n", stderr)
            }
        }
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
        button.image = NSImage(systemSymbolName: isCollecting ? "square.stack.3d.up.fill" : "scissors", accessibilityDescription: "Snipping Tool")
        button.title = countdown > 0 ? " \(countdown)" : (isCollecting ? " \(collected.count)" : "")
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

        if isCollecting {
            let copyAll = NSMenuItem(
                title: collected.count == 1 ? "Copy 1 Collected Snip" : "Copy All \(collected.count) Collected Snips",
                action: #selector(menuCopyCollection),
                keyEquivalent: ""
            )
            copyAll.target = self
            copyAll.isEnabled = !collected.isEmpty
            menu.addItem(copyAll)
            let stop = NSMenuItem(title: "Stop Collecting", action: #selector(menuStopCollecting), keyEquivalent: "")
            stop.target = self
            menu.addItem(stop)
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
        repeatItem.isEnabled = (settings.lastRegion != nil)
        menu.addItem(repeatItem)

        if !isCollecting {
            let collectItem = NSMenuItem(title: "Collect Several Snips…", action: #selector(menuStartCollecting), keyEquivalent: "")
            collectItem.target = self
            menu.addItem(collectItem)
        }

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

    @objc private func menuStartCollecting() {
        startCollecting()
    }

    @objc private func menuCopyCollection() {
        copyCollection()
    }

    @objc private func menuStopCollecting() {
        endCollecting()
    }

    @objc private func menuDuplicate() { editorManager.activeController?.duplicateSelection() }
    @objc private func menuBringForward() { editorManager.activeController?.reorderSelection(forward: true) }
    @objc private func menuSendBackward() { editorManager.activeController?.reorderSelection(forward: false) }
    @objc private func menuRotateLeft() { editorManager.activeController?.reorient(.rotateLeft) }
    @objc private func menuRotateRight() { editorManager.activeController?.reorient(.rotateRight) }
    @objc private func menuFlipHorizontal() { editorManager.activeController?.reorient(.flipHorizontal) }
    @objc private func menuFlipVertical() { editorManager.activeController?.reorient(.flipVertical) }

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
        if panel.runModal() == .OK, let url = panel.url { openImageFile(url) }
    }

    /// Opens a file for editing without ever writing back to it; only Save As can replace the original.
    private func openImageFile(_ url: URL) {
        if editorManager.focusEditor(ofSavedSnip: url) { return }
        autoSaveStore.waitForPendingWrites()
        guard let data = try? Data(contentsOf: url),
              let raw = ImageEncoder.decodeImage(data),
              let srgb = ImageEncoder.convertToSRGB(raw)
        else {
            toastController.showBanner(
                title: "Couldn't open that file",
                subtitle: url.lastPathComponent,
                symbol: "exclamationmark.triangle",
                displayGeometry: captureEngine.currentDisplayLayout()?.displays.first
            )
            return
        }
        var scale: CGFloat = 1.0
        if let dpi = ImageEncoder.readImageDPI(data), dpi.dpiWidth > 100 {
            scale = CGFloat((dpi.dpiWidth / 72.0).rounded())
        }
        let doc = SnipDocument(baseImage: srgb, scaleFactor: scale, captureMode: .rectangle)
        editorManager.openDocument(doc, autoSavedURL: nil, originalFile: url, copiedChangeCount: nil)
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
        guard let last = settings.lastRegion,
              let geometry = captureEngine.currentDisplayLayout()?.display(forID: last.displayID)
        else {
            triggerSnip(fromOwnWindow: false, overrideMode: .rectangle)
            return
        }
        captureWithoutOverlay { [captureEngine, settings] in
            let frame = try await captureEngine.captureSingleDisplay(displayID: last.displayID, showsCursor: settings.includeCursor)
            let pixels = geometry.displayPixelRect(fromLocalFlippedRect: last.localRect)
            guard let cropped = ImageEncoder.cropAndConvertToSRGB(frame, pixelRect: pixels) else {
                throw CaptureEngineError.missingSDRImage(displayID: last.displayID)
            }
            return (SnipDocument(baseImage: cropped, scaleFactor: geometry.scaleFactor, captureMode: .rectangle), geometry)
        }
    }

    /// Takes the whole display under the pointer immediately, with no overlay.
    private func captureCurrentDisplay() {
        captureWithoutOverlay { [captureEngine, settings] in
            let (image, geometry) = try await captureEngine.captureCursorDisplay(showsCursor: settings.includeCursor)
            return (SnipDocument(baseImage: image, scaleFactor: geometry.scaleFactor, captureMode: .fullScreen), geometry)
        }
    }

    private func captureWithoutOverlay(_ capture: @escaping () async throws -> (SnipDocument, DisplayGeometry)) {
        guard !captureInFlight, !overlayController.isPresenting, !scrollingController.isCapturing else { return }
        guard captureEngine.hasScreenRecordingPermission else {
            onboardingController.show()
            return
        }
        toastController.dismiss()
        captureInFlight = true
        Task { @MainActor [weak self] in
            defer { self?.captureInFlight = false }
            do {
                let (doc, geometry) = try await capture()
                await self?.handleCapturedDocument(doc, displayGeometry: geometry, openEditorDirectly: false)
            } catch {
                self?.reportCaptureFailure(error)
            }
        }
    }

    private func reportCaptureFailure(_ error: any Error) {
        fputs("[SnippingTool] Capture failed: \(error.localizedDescription)\n", stderr)
        toastController.showBanner(
            title: "Capture failed",
            subtitle: error.localizedDescription,
            symbol: "exclamationmark.triangle",
            displayGeometry: captureEngine.currentDisplayLayout()?.displays.first
        )
    }

    // MARK: - Collecting Several Snips

    private func startCollecting() {
        isCollecting = true
        collected = []
        updateStatusItemAppearance(button: statusItem?.button, countdown: 0)
        toastController.showBanner(
            title: "Collecting snips",
            subtitle: "Snip as usual, then copy them all from the menu bar.",
            symbol: "square.stack.3d.up",
            displayGeometry: nil
        )
    }

    private func collect(_ url: URL, displayGeometry: DisplayGeometry?) {
        isCollecting = true
        if !collected.contains(url) { collected.append(url) }
        updateStatusItemAppearance(button: statusItem?.button, countdown: 0)
        let shortcut = settings.extraHotkeys[.collect].map { "Press \($0.displayString)" } ?? "Right-click the menu bar icon"
        toastController.showBanner(
            title: collected.count == 1 ? "1 snip collected" : "\(collected.count) snips collected",
            subtitle: "\(shortcut) to copy them all.",
            symbol: "square.stack.3d.up",
            displayGeometry: displayGeometry
        )
    }

    private func copyCollection() {
        autoSaveStore.waitForPendingWrites()
        let files = collected.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else {
            endCollecting()
            return
        }
        let copied = clipboardService.copyFiles(files)
        toastController.showBanner(
            title: copied ? (files.count == 1 ? "1 snip copied" : "\(files.count) snips copied") : "Couldn't copy the snips",
            subtitle: copied ? "Paste them into a chat, a folder or a terminal." : "The clipboard refused them. Try again.",
            symbol: copied ? "checkmark.circle.fill" : "exclamationmark.triangle",
            displayGeometry: nil
        )
        if copied { endCollecting() }
    }

    private func endCollecting() {
        isCollecting = false
        collected = []
        updateStatusItemAppearance(button: statusItem?.button, countdown: 0)
    }

    // MARK: - File Paths & the User's Command

    private func copyPath(of url: URL) {
        autoSaveStore.waitForPendingWrites()
        clipboardService.copyText(url.path)
    }

    /// Writes `image` to a throwaway file and runs the command on that, so an edited picture is what gets sent.
    private func runSnipCommand(on image: CGImage, scaleFactor: CGFloat, displayGeometry: DisplayGeometry?) {
        let clipboard = NSPasteboard.general.changeCount
        var file: URL?
        file = autoSaveStore.saveInBackground(image: image, scaleFactor: scaleFactor, inLibrary: false) { [weak self] saved in
            guard saved, let file else { return }
            self?.runSnipCommand(on: file, clipboardAtStart: clipboard, displayGeometry: displayGeometry)
        }
    }

    private func runSnipCommand(on file: URL, clipboardAtStart: Int, displayGeometry: DisplayGeometry?) {
        let command = settings.snipCommand
        Task { @MainActor [weak self] in
            let result = await SnipCommand.run(command, file: file)
            guard let self else { return }
            if result.exitCode != 0 {
                let detail = result.errorOutput.split(whereSeparator: \.isNewline).last.map(String.init)
                fputs("[SnippingTool] Snip command failed (\(result.exitCode)): \(result.errorOutput)\n", stderr)
                self.toastController.report(
                    title: "Command failed (exit \(result.exitCode))",
                    subtitle: detail ?? "It printed no error.",
                    symbol: "exclamationmark.triangle",
                    displayGeometry: displayGeometry
                )
            } else if let link = result.link {
                // Never replace something copied while the command was running.
                let copied = NSPasteboard.general.changeCount == clipboardAtStart && self.clipboardService.copyText(link)
                self.toastController.report(
                    title: copied ? "Link copied" : "Link ready",
                    subtitle: link,
                    symbol: "link",
                    displayGeometry: displayGeometry
                )
            } else {
                self.toastController.report(
                    title: "Command finished",
                    subtitle: file.lastPathComponent,
                    symbol: "checkmark.circle.fill",
                    displayGeometry: displayGeometry
                )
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
        action: SnipAction = .standard,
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
                        action: action,
                        compositeTarget: compositeTarget
                    )
                }
            )
        } else {
            executeFreezeAndCapture(
                openEditorDirectly: fromOwnWindow,
                overrideMode: overrideMode,
                action: action,
                compositeTarget: compositeTarget
            )
        }
    }

    private func executeFreezeAndCapture(
        openEditorDirectly: Bool,
        overrideMode: CaptureMode?,
        action: SnipAction,
        compositeTarget: CompositeRequest?
    ) {
        guard !captureInFlight, let layout = captureEngine.currentDisplayLayout() else { return }
        captureInFlight = true
        let startedAt = CFAbsoluteTimeGetCurrent()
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

            // The screen dims at once, then each display freezes as its frame lands.
            let token = self.overlayController.begin(
                layout: layout,
                initialMode: initialMode,
                options: OverlayOptions(
                    windowCaptureIsolatedDefault: self.settings.windowCaptureIsolatedDefault,
                    adjustByDefault: self.settings.adjustBeforeCapture && compositeTarget == nil,
                    loupeAlwaysOn: self.settings.overlayLoupe,
                    guidesOn: self.settings.overlayGuides,
                    lastRegion: self.settings.lastRegion
                ),
                dimsImmediately: self.captureEngine.canExcludeOwnWindows,
                startedAt: startedAt,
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
                },
                completion: { [weak self] outcome in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.handleOverlayOutcome(
                            outcome,
                            openEditorDirectly: openEditorDirectly,
                            requestedAction: action,
                            compositeTarget: compositeTarget
                        )
                    }
                }
            )

            do {
                _ = try await self.captureEngine.captureAllDisplays(
                    excludingOwnApp: true,
                    showsCursor: self.settings.includeCursor,
                    onWindows: { [weak self] in self?.overlayController.setWindows($0, for: token) },
                    onFrame: { [weak self] in self?.overlayController.reveal($0, for: token) }
                )
                self.overlayController.hideDisplaysWithoutFrame(for: token)
                // Isolated capture and rounded corners need fresh window handles; fetch them once the overlay is up.
                Task { @MainActor [captureEngine = self.captureEngine] in
                    await captureEngine.refreshWindowsForIsolatedCapture()
                }
            } catch {
                self.overlayController.dismiss(outcome: nil)
                self.reportCaptureFailure(error)
            }
        }
    }

    private func handleOverlayOutcome(
        _ outcome: OverlayOutcome,
        openEditorDirectly: Bool,
        requestedAction: SnipAction,
        compositeTarget: CompositeRequest?
    ) async {
        // Handle "Add Capture / Side-by-Side" bound specifically to this accepted capture request.
        if let compositeReq = compositeTarget {
            guard let controller = compositeReq.controller else { return }
            switch outcome {
            case .captured(let image, let scale, _, _, _, _):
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

        case .pickedColor(let hex, let geom):
            clipboardService.copyText(hex)
            toastController.showBanner(title: "\(hex) copied", subtitle: "Color under the pointer", symbol: "eyedropper", displayGeometry: geom)

        case .captured(let image, let scale, let mode, let geom, let localRect, let action):
            if mode == .rectangle, let localRect {
                settings.lastRegion = OverlayRegion(displayID: geom.displayID, localRect: localRect)
            }
            let doc = SnipDocument(baseImage: image, scaleFactor: scale, captureMode: mode)
            await handleCapturedDocument(
                doc,
                displayGeometry: geom,
                openEditorDirectly: openEditorDirectly,
                action: action == .standard ? requestedAction : action
            )

        case .capturedFrozenWindow(let candidate, let frozenCrop, let scale, let geom):
            let refined = await captureEngine.refineWindowCropCorners(
                windowID: candidate.windowID,
                frozenCrop: frozenCrop,
                timeoutMs: 250
            )
            let doc = SnipDocument(baseImage: refined, scaleFactor: scale, captureMode: .window)
            await handleCapturedDocument(doc, displayGeometry: geom, openEditorDirectly: openEditorDirectly, action: requestedAction)

        case .requestedIsolatedWindow(let candidate, _, let scale, let geom):
            // Never silently export an occluded display crop when the user explicitly asked for isolated capture.
            do {
                let finalImage = try await captureEngine.captureIsolatedWindow(windowID: candidate.windowID)
                let doc = SnipDocument(baseImage: finalImage, scaleFactor: scale, captureMode: .window)
                await handleCapturedDocument(doc, displayGeometry: geom, openEditorDirectly: openEditorDirectly, action: requestedAction)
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
                    await self.handleCapturedDocument(doc, displayGeometry: display, openEditorDirectly: openEditorDirectly, action: requestedAction)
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

    private enum Presentation {
        case toast, editor, banner, pin
    }

    private func handleCapturedDocument(
        _ doc: SnipDocument,
        displayGeometry: DisplayGeometry,
        openEditorDirectly: Bool,
        action: SnipAction = .standard
    ) async {
        var copies = settings.autoCopyOnCapture
        var saves = settings.autoSaveEnabled
        var presentation: Presentation
        switch settings.postHotkeyBehavior {
        case .toast: presentation = .toast
        case .openEditor: presentation = .editor
        case .copyOnly: presentation = .banner
        }
        if openEditorDirectly { presentation = .editor }

        switch action {
        case .standard:
            if presentation == .banner { copies = true }
        case .copy:
            copies = true
            saves = false
            presentation = .banner
        case .save:
            copies = false
            saves = true
            presentation = .banner
        case .edit:
            presentation = .editor
        case .pin:
            presentation = .pin
        case .text:
            await performInstantOCRorQR(on: doc.baseImage, displayGeometry: displayGeometry)
            return
        }
        let collects = isCollecting && action == .standard && !openEditorDirectly
        if collects { copies = false }

        var copiedChangeCount: Int?
        let copiedAt1x = settings.copyAt1x
        if copies {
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
        let runsCommand = settings.runCommandAutomatically && settings.hasSnipCommand
        let clipboardAtStart = NSPasteboard.general.changeCount
        var file: URL?
        if saves || collects || runsCommand {
            file = autoSaveStore.saveInBackground(
                image: doc.baseImage,
                scaleFactor: doc.scaleFactor,
                createdAt: doc.createdAt,
                inLibrary: saves
            ) { [weak self] saved in
                guard let self else { return }
                if action == .save || !saved {
                    self.toastController.report(
                        title: saved ? "Snip saved" : "Couldn't save the snip",
                        subtitle: saved ? (file?.lastPathComponent ?? "") : "Check the folder in Settings → After Snip.",
                        symbol: saved ? "checkmark.circle.fill" : "exclamationmark.triangle",
                        displayGeometry: displayGeometry
                    )
                }
                if saved, runsCommand, let file {
                    self.runSnipCommand(on: file, clipboardAtStart: clipboardAtStart, displayGeometry: displayGeometry)
                }
            }
        }
        let autoSavedURL = saves ? file : nil

        if collects, let file {
            collect(file, displayGeometry: displayGeometry)
            return
        }

        switch presentation {
        case .editor:
            editorManager.openDocument(doc, autoSavedURL: autoSavedURL, copiedChangeCount: copiedChangeCount)

        case .pin:
            pinImage(doc.baseImage, scaleFactor: doc.scaleFactor, createdAt: doc.createdAt)

        case .banner:
            guard action != .save else { return }
            let copied = copiedChangeCount != nil
            toastController.showBanner(
                title: copied ? (copiedAt1x ? "Snip copied at 1×" : "Snip copied to clipboard") : "Couldn't copy the snip",
                subtitle: copied ? "\(doc.baseImage.width) × \(doc.baseImage.height) px" : "The clipboard refused it. Try again.",
                symbol: copied ? "checkmark.circle.fill" : "exclamationmark.triangle",
                displayGeometry: displayGeometry
            )

        case .toast:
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
                },
                onCopyPath: autoSavedURL.map { url in { [weak self] in self?.copyPath(of: url) } },
                onRunCommand: settings.hasSnipCommand && !runsCommand
                    ? { [weak self] in self?.runSnipCommand(on: doc.baseImage, scaleFactor: doc.scaleFactor, displayGeometry: displayGeometry) }
                    : nil
            )
        }
    }
}
