import AppKit
import Foundation
import SnipCore

/// Coordinates native macOS tabbed `NSWindow` instances for `EditorWindowController`.
final class EditorWindowManager {
    private let settings: SettingsStore
    private let autoSaveStore: AutoSaveStore
    private let clipboardService: ClipboardService
    private var controllers: [EditorWindowController] = []

    var onRequestNewSnip: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onVisibilityChanged: (() -> Void)?

    init(settings: SettingsStore, autoSaveStore: AutoSaveStore, clipboardService: ClipboardService) {
        self.settings = settings
        self.autoSaveStore = autoSaveStore
        self.clipboardService = clipboardService
    }

    var hasVisibleEditor: Bool {
        controllers.contains { $0.isVisible }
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

    func openDocument(_ document: SnipDocument, autoSavedURL: URL?, copiedChangeCount: Int?) {
        // Reuse an empty visible tab if one exists; otherwise open a new native tab alongside existing snips.
        if let emptyTab = controllers.first(where: { $0.isVisible && !$0.state.hasDocument }) {
            emptyTab.openDocument(document, autoSavedURL: autoSavedURL, copiedChangeCount: copiedChangeCount)
            return
        }

        let hostWindow = controllers.last(where: { $0.isVisible })?.nsWindow
        let controller = makeController()
        if let hostWindow {
            let childWin = controller.prepareWindowForTabbing()
            hostWindow.addTabbedWindow(childWin, ordered: .above)
        }
        controller.openDocument(document, autoSavedURL: autoSavedURL, copiedChangeCount: copiedChangeCount)
    }

    func openRecent(_ entry: RecentSnipEntry) {
        guard let data = try? Data(contentsOf: entry.fileURL),
              let raw = ImageEncoder.decodeImage(data),
              let srgb = ImageEncoder.convertToSRGB(raw)
        else {
            return
        }
        let doc = SnipDocument(
            baseImage: srgb,
            scaleFactor: entry.scaleFactor,
            captureMode: .rectangle,
            createdAt: entry.createdAt
        )
        openDocument(doc, autoSavedURL: entry.fileURL, copiedChangeCount: nil)
    }

    private func makeController() -> EditorWindowController {
        let c = EditorWindowController(
            settings: settings,
            autoSaveStore: autoSaveStore,
            clipboardService: clipboardService
        )
        c.onRequestNewSnip = { [weak self] in self?.onRequestNewSnip?() }
        c.onOpenSettings = { [weak self] in self?.onOpenSettings?() }
        c.onVisibilityChanged = { [weak self] _ in self?.onVisibilityChanged?() }
        c.onClosed = { [weak self] closed in
            self?.controllers.removeAll { $0 === closed }
            self?.onVisibilityChanged?()
        }
        controllers.append(c)
        return c
    }
}
