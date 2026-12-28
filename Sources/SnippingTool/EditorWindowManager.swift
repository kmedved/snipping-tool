import AppKit
import CoreGraphics
import Foundation
import SnipCore

/// Coordinates native macOS tabbed `NSWindow` instances for `EditorWindowController`.
final class EditorWindowManager {
    private let settings: SettingsStore
    private let autoSaveStore: AutoSaveStore
    private let clipboardService: ClipboardService
    private(set) var controllers: [EditorWindowController] = []

    var onRequestNewSnip: (() -> Void)?
    var onStartSpecificMode: ((CaptureMode) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenFile: (() -> Void)?
    var onOpenClipboard: (() -> Void)?
    var onRepeatLastArea: (() -> Void)?
    var onOpenLibrary: (() -> Void)?
    var onPinImage: ((CGImage, CGFloat, Date) -> Void)?
    var onCopyPath: ((URL) -> Void)?
    var onRunCommand: ((SnipDocument, CGImage) -> Void)?
    var onAddCapture: ((EditorWindowController, ImageTransforms.CompositeDirection) -> Void)?
    var onVisibilityChanged: (() -> Void)?

    init(settings: SettingsStore, autoSaveStore: AutoSaveStore, clipboardService: ClipboardService) {
        self.settings = settings
        self.autoSaveStore = autoSaveStore
        self.clipboardService = clipboardService
    }

    var hasVisibleEditor: Bool {
        controllers.contains { $0.isVisible || ($0.nsWindow?.isMiniaturized == true) }
    }

    var activeController: EditorWindowController? {
        if let key = NSApp.keyWindow,
           let match = controllers.first(where: { $0.nsWindow === key })
        {
            return match
        }
        if let main = NSApp.mainWindow,
           let match = controllers.first(where: { $0.nsWindow === main })
        {
            return match
        }
        return controllers.last(where: { $0.isVisible }) ?? controllers.last
    }

    func showEmptyOrCurrent() {
        if let visible = activeController, visible.isVisible {
            visible.showEmptyOrCurrent()
            return
        }
        let controller = makeController()
        controller.showEmptyOrCurrent()
    }

    func openNewTab() {
        let hostWindow = activeController?.nsWindow
        let controller = makeController()
        if let hostWindow, hostWindow.isVisible {
            let childWin = controller.prepareWindowForTabbing()
            hostWindow.addTabbedWindow(childWin, ordered: .above)
        }
        controller.showEmptyOrCurrent()
    }

    /// Asks about edits that exist nowhere else. Returns false if the user wants to keep working.
    func confirmDiscardingUnsavedEdits() -> Bool {
        controllers.allSatisfy { $0.confirmDiscardingUnsavedEdits() }
    }

    func flushPendingEdits() {
        for controller in controllers { controller.flushPendingEdits() }
    }

    /// `autoSavedURL` is a snip of ours that edits are written back to; `originalFile` is a file the user opened,
    /// which is only ever replaced through Save As.
    func openDocument(_ document: SnipDocument, autoSavedURL: URL?, originalFile: URL? = nil, copiedChangeCount: Int?) {
        var document = document
        var copiedChangeCount = copiedChangeCount
        if let autoSavedURL {
            if focusEditor(ofSavedSnip: autoSavedURL) { return }
            // A thumbnail toast still holds the capture as it was; if it has been edited since, open that instead.
            if autoSaveStore.wasRevised(autoSavedURL),
               let current = autoSaveStore.loadSavedSnip(autoSavedURL, scaleFactor: document.scaleFactor, createdAt: document.createdAt)
            {
                document = current
                copiedChangeCount = nil
            }
        }
        showDocument(document, autoSavedURL: autoSavedURL, originalFile: originalFile, copiedChangeCount: copiedChangeCount)
    }

    private func showDocument(_ document: SnipDocument, autoSavedURL: URL?, originalFile: URL?, copiedChangeCount: Int?) {
        if let emptyTab = controllers.first(where: { $0.isVisible && !$0.state.hasDocument }) {
            emptyTab.openDocument(document, autoSavedURL: autoSavedURL, originalFile: originalFile, copiedChangeCount: copiedChangeCount)
            return
        }

        let hostWindow = controllers.last(where: { $0.isVisible })?.nsWindow
        let controller = makeController()
        if let hostWindow {
            let childWin = controller.prepareWindowForTabbing()
            hostWindow.addTabbedWindow(childWin, ordered: .above)
        }
        controller.openDocument(document, autoSavedURL: autoSavedURL, originalFile: originalFile, copiedChangeCount: copiedChangeCount)
    }

    func openRecent(_ entry: RecentSnipEntry) {
        if focusEditor(ofSavedSnip: entry.fileURL) { return }
        guard let doc = autoSaveStore.loadSavedSnip(entry.fileURL, scaleFactor: entry.scaleFactor, createdAt: entry.createdAt) else { return }
        showDocument(doc, autoSavedURL: entry.fileURL, originalFile: nil, copiedChangeCount: nil)
    }

    /// A saved snip has one editor at most, because two would overwrite each other's edits. Brings the one that has
    /// it open to the front, unless the file has changed under it, in which case it is let go of and this returns false.
    func focusEditor(ofSavedSnip url: URL) -> Bool {
        guard let editor = controllers.first(where: { $0.isEditing(savedSnip: url) }) else { return false }
        guard autoSaveStore.isUnchangedOnDisk(url) else {
            editor.detachFromSavedSnip()
            return false
        }
        editor.showEmptyOrCurrent()
        return true
    }

    /// Save As replaced `url` from another window, so an editor attached to it may no longer save over it.
    func savedSnipWasReplaced(_ url: URL) {
        for controller in controllers where controller.isEditing(savedSnip: url) { controller.detachFromSavedSnip() }
    }

    /// The file at `url` holds a new picture.
    func fileWasOverwritten(_ url: URL) {
        for controller in controllers { controller.fileWasOverwritten(url) }
    }

    private func makeController() -> EditorWindowController {
        let c = EditorWindowController(
            settings: settings,
            autoSaveStore: autoSaveStore,
            clipboardService: clipboardService
        )
        c.onRequestNewSnip = { [weak self] in self?.onRequestNewSnip?() }
        c.onStartSpecificMode = { [weak self] mode in self?.onStartSpecificMode?(mode) }
        c.onOpenSettings = { [weak self] in self?.onOpenSettings?() }
        c.onOpenFile = { [weak self] in self?.onOpenFile?() }
        c.onOpenClipboard = { [weak self] in self?.onOpenClipboard?() }
        c.onRepeatLastArea = { [weak self] in self?.onRepeatLastArea?() }
        c.onOpenLibrary = { [weak self] in self?.onOpenLibrary?() }
        c.onPinImage = { [weak self] img, scale, date in self?.onPinImage?(img, scale, date) }
        c.onOpenRecent = { [weak self] entry in self?.openRecent(entry) }
        c.onCopyPath = { [weak self] url in self?.onCopyPath?(url) }
        c.onRunCommand = { [weak self] doc, image in self?.onRunCommand?(doc, image) }
        c.onAddCapture = { [weak self] ctrl, dir in self?.onAddCapture?(ctrl, dir) }
        c.onVisibilityChanged = { [weak self] _ in self?.onVisibilityChanged?() }
        c.onClosed = { [weak self] closed in
            self?.controllers.removeAll { $0 === closed }
            self?.onVisibilityChanged?()
        }
        controllers.append(c)
        return c
    }
}
