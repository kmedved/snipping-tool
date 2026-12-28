import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import QuartzCore
import SnipCore

/// Behaviour checks for the overlay and the editor's file handling, run by `SelfTestRunner` inside the signed app.
/// Everything uses synthetic pictures, a scratch settings domain and the self-test output folder.
final class SelfTestProbes {
    private let outDir: URL
    private let captureEngine: CaptureEngine
    private let clipboardService: ClipboardService
    private let settings: SettingsStore
    private let store: AutoSaveStore
    private static let defaultsSuite = "com.kmedved.SnippingTool.selftest"
    private(set) var failures: [String] = []

    init(outDir: URL, captureEngine: CaptureEngine, clipboardService: ClipboardService) {
        self.outDir = outDir
        self.captureEngine = captureEngine
        self.clipboardService = clipboardService
        let defaults = UserDefaults(suiteName: Self.defaultsSuite)!
        defaults.removePersistentDomain(forName: Self.defaultsSuite)
        settings = SettingsStore(defaults: defaults)
        settings.autoSaveFolderPath = outDir.appendingPathComponent("library").path
        settings.snipCommand = "upload {file}"
        store = AutoSaveStore(settings: settings)
    }

    func cleanUp() {
        UserDefaults.standard.removePersistentDomain(forName: Self.defaultsSuite)
    }

    private func check(_ ok: Bool, _ message: String) {
        if !ok { failures.append(message) }
    }

    // MARK: - Hotkey-to-overlay latency

    /// Runs the same capture-and-reveal path as the hotkey. `idle` samples follow a few seconds of doing nothing.
    func measureOverlayLatency(layout: DisplaySpaceLayout) async -> (quick: [Double], idle: [Double], dim: [Double]) {
        let overlay = OverlayController()
        overlay.prewarm(layout: layout)
        await probeEarlyDimming(overlay: overlay, layout: layout)
        var samples: [Double] = []
        var dims: [Double] = []
        for i in 0..<14 {
            try? await Task.sleep(for: .milliseconds(i < 10 ? 150 : 3000))
            let token = overlay.begin(layout: layout, initialMode: .rectangle, dimsImmediately: captureEngine.canExcludeOwnWindows) { _ in }
            _ = try? await captureEngine.captureAllDisplays(
                onWindows: { overlay.setWindows($0, for: token) },
                onFrame: { overlay.reveal($0, for: token) }
            )
            samples.append(overlay.lastRevealMs)
            dims.append(overlay.lastDimMs)
            try? await Task.sleep(for: .milliseconds(40))
            overlay.dismiss(outcome: nil)
        }
        return (Array(samples[1..<10]), Array(samples[10...]), dims)
    }

    /// The overlay dims the live screen before the shot is taken, so prove the dimming never lands in the shot.
    /// Compares average brightness in memory only; no screen content is written anywhere.
    private func probeEarlyDimming(overlay: OverlayController, layout: DisplaySpaceLayout) async {
        guard let display = layout.displays.first else { return }
        func brightness(excludingOwnApp: Bool) async -> Double? {
            guard let shot = try? await captureEngine.captureSingleDisplay(displayID: display.displayID, excludingOwnApp: excludingOwnApp),
                  let small = ImageEncoder.resize(shot, width: 96, height: 64),
                  let bytes = ImageEncoder.rgba8Bytes(for: small)
            else { return nil }
            return stride(from: 0, to: bytes.count, by: 4).reduce(0.0) { $0 + Double(bytes[$1]) + Double(bytes[$1 + 1]) + Double(bytes[$1 + 2]) }
                / Double(bytes.count / 4 * 3)
        }
        check(captureEngine.canExcludeOwnWindows, "Early dimming: this app was not found in the shareable content")
        let plain = await brightness(excludingOwnApp: true)
        overlay.begin(layout: layout, initialMode: .rectangle, dimsImmediately: true) { _ in }
        try? await Task.sleep(for: .milliseconds(60))
        let excluded = await brightness(excludingOwnApp: true)
        let included = await brightness(excludingOwnApp: false)
        overlay.dismiss(outcome: nil)
        guard let plain, let excluded, let included else {
            failures.append("Early dimming: a capture failed")
            return
        }
        check(abs(plain - excluded) < 2, "Early dimming leaked into the shot: brightness \(plain) became \(excluded)")
        // Only meaningful when the screen isn't black already.
        if plain > 15 { check(included < plain * 0.85, "Early dimming was not on screen: \(plain) vs \(included)") }
    }

    // MARK: - Overlay behaviour

    func probeOverlay() {
        let geometry = DisplayGeometry(
            displayID: 9,
            cgBounds: CGGlobalRect(x: 0, y: 0, width: 800, height: 600),
            appKitFrame: AppKitGlobalRect(x: 0, y: 0, width: 800, height: 600),
            scaleFactor: 2
        )
        let layout = DisplaySpaceLayout(primaryDisplayHeight: 600, displays: [geometry])
        guard let frame = ImageEncoder.makeTestPatternImage(width: 1600, height: 1200) else { return }
        let window = WindowCandidate(
            windowID: 77, ownerPID: 1, ownerName: "Probe", title: "", layer: 0,
            cgBounds: CGGlobalRect(x: 100, y: 100, width: 300, height: 200)
        )

        let panel = OverlayPanel()
        panel.setFrame(CGRect(x: 0, y: 0, width: 800, height: 600), display: false)
        let view = OverlayCanvasView(geometry: geometry, pillState: OverlayModePillState(mode: .rectangle))
        panel.contentView = view
        // AppKit only routes mouse events to a window that is on screen; this one stays invisible.
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        var results: [OverlaySelectionResult] = []
        var cancels = 0
        var recalls = 0
        view.onSelect = { results.append($0) }
        view.onCancel = { cancels += 1 }
        view.onRecallLastRegion = { recalls += 1 }

        func start(_ options: OverlayOptions = OverlayOptions()) {
            results = []
            view.endSession()
            view.beginSession(layout: layout, mode: .rectangle, options: options, showsPill: false, hideScrimForAlignmentTest: false)
            view.setWindows([window])
            view.show(frame)
        }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ mods: NSEvent.ModifierFlags = []) {
            panel.sendEvent(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 600 - y), modifierFlags: mods, timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )!)
        }
        func drag(_ a: CGPoint, _ b: CGPoint, down: NSEvent.ModifierFlags = [], up: NSEvent.ModifierFlags = []) {
            mouse(.leftMouseDown, a.x, a.y, down)
            mouse(.leftMouseDragged, b.x, b.y, up)
            mouse(.leftMouseUp, b.x, b.y, up)
        }
        func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
            )!
        }
        func rectangle() -> (CGRect, SnipAction)? {
            if case .rectangle(_, let rect, let action)? = results.last { return (rect, action) }
            return nil
        }
        let a = CGPoint(x: 420, y: 320), b = CGPoint(x: 520, y: 380)
        let dragged = CGRect(x: 420, y: 320, width: 100, height: 60)

        start()
        drag(a, b)
        check(results.count == 1 && rectangle()?.0 == dragged && rectangle()?.1 == .standard, "Overlay: a plain drag must capture on release")

        start()
        drag(a, b, up: .control)
        check(results.isEmpty, "Overlay: releasing with Control must not capture yet")
        view.keyDown(with: key(124, "\u{F703}"))
        view.keyDown(with: key(125, "\u{F701}", .shift))
        view.keyDown(with: key(124, "\u{F703}", .option))
        view.keyDown(with: key(36, "\r"))
        check(
            rectangle()?.0 == CGRect(x: 420.5, y: 325, width: 100.5, height: 60),
            "Overlay: arrow keys moved the selection to \(String(describing: rectangle()?.0))"
        )

        start()
        drag(a, b, down: .control, up: .control)
        check(results.isEmpty && cancels == 0, "Overlay: holding Control for the whole drag must open the adjust step")
        drag(CGPoint(x: 520, y: 380), CGPoint(x: 560, y: 400))
        drag(CGPoint(x: 470, y: 350), CGPoint(x: 460, y: 340))
        check(view.performKeyEquivalent(with: key(8, "c", .command)), "Overlay: Command-C must be handled while adjusting")
        check(
            rectangle()?.0 == CGRect(x: 410, y: 310, width: 140, height: 80) && rectangle()?.1 == .copy,
            "Overlay: handle and move drags gave \(String(describing: rectangle()))"
        )

        start(OverlayOptions(adjustByDefault: true))
        drag(a, b)
        check(results.isEmpty, "Overlay: the adjust-first setting must hold the capture")
        start(OverlayOptions(adjustByDefault: true))
        drag(a, b, up: .control)
        check(results.count == 1, "Overlay: Control must invert the adjust-first setting")

        start()
        drag(CGPoint(x: 200, y: 200), CGPoint(x: 201, y: 200))
        if case .window(_, let hit, false)? = results.last { check(hit.windowID == 77, "Overlay: clicked the wrong window") } else {
            failures.append("Overlay: a click in Rectangle mode must take the window under it")
        }
        start()
        drag(CGPoint(x: 700, y: 500), CGPoint(x: 700, y: 500))
        check(results.isEmpty, "Overlay: a click on the bare desktop must not capture")

        // A long, 1 pt thin drag across the window asked for a sliver, not for the window.
        start()
        drag(CGPoint(x: 110, y: 200), CGPoint(x: 390, y: 201))
        check(results.isEmpty && cancels == 0, "Overlay: a thin drag must capture nothing, got \(String(describing: results.last))")
        start()
        mouse(.leftMouseDown, 200, 200)
        mouse(.leftMouseDragged, 300, 260)
        mouse(.leftMouseDragged, 200, 200)
        mouse(.leftMouseUp, 200, 200)
        check(results.isEmpty, "Overlay: a drag that returns to its start must not count as a click")
        drag(CGPoint(x: 200, y: 200), CGPoint(x: 202, y: 202))
        if case .window? = results.last {} else { failures.append("Overlay: a slightly shaky click must still take the window") }
        results = []

        view.keyDown(with: key(15, "r"))
        check(recalls == 1, "Overlay: R must recall the last region")
        view.keyDown(with: key(53, "\u{1B}"))
        check(cancels == 1, "Overlay: Esc must cancel")
        view.endSession()
        panel.close()
    }

    // MARK: - Editor file safety

    func probeEditorFiles() {
        guard let picture = ImageEncoder.makeTestPatternImage(width: 400, height: 300),
              let jpeg = ImageEncoder.encodeJPEG(picture)
        else { return }
        func makeEditor() -> EditorWindowController {
            EditorWindowController(settings: settings, autoSaveStore: store, clipboardService: clipboardService)
        }
        func addArrow(_ editor: EditorWindowController) {
            editor.scrollCanvas?.appendExternalAnnotations(
                [.shape(id: UUID(), kind: .arrow, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 200, y: 160), color: .red, lineWidthPx: 8, fill: nil)],
                actionName: "Probe"
            )
        }

        // A file the user opened is never written to, and closing asks about its edits.
        let original = outDir.appendingPathComponent("original.jpg")
        try? ImageEncoder.writeAtomically(jpeg, to: original)
        let opened = makeEditor()
        opened.openDocument(SnipDocument(baseImage: picture, scaleFactor: 1, captureMode: .rectangle), autoSavedURL: nil, originalFile: original, copiedChangeCount: nil)
        check(!opened.state.hasUnsavedEdits, "Editor: a freshly opened file must not count as edited")
        addArrow(opened)
        opened.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        opened.flushPendingEdits()
        store.waitForPendingWrites()
        check((try? Data(contentsOf: original)) == jpeg, "Editor: editing an opened file changed the original on disk")
        check(opened.state.hasUnsavedEdits, "Editor: edits to an opened file must be protected on close")
        opened.nsWindow?.close()

        // An auto-saved snip is written back on quit and stays editable until something is redacted.
        let doc = SnipDocument(baseImage: picture, scaleFactor: 2, captureMode: .rectangle)
        let saved = store.saveInBackground(image: picture, scaleFactor: 2)
        store.waitForPendingWrites()
        let before = try? Data(contentsOf: saved)
        let editor = makeEditor()
        editor.openDocument(doc, autoSavedURL: saved, copiedChangeCount: nil)
        addArrow(editor)
        editor.flushPendingEdits()
        store.waitForPendingWrites()
        let edited = (try? Data(contentsOf: saved)) ?? Data()
        check(before != nil && edited != before, "Editor: quitting must write pending edits to the saved snip")
        check(EditableSnipStore.document(for: saved, flattenedPNG: edited)?.annotations.count == 1, "Editor: a reopened snip must keep its arrow editable")
        check(EditableSnipStore.document(for: saved, flattenedPNG: before ?? Data()) == nil, "Editor: stale editable data must not match another picture")

        editor.scrollCanvas?.appendExternalAnnotations([.redact(id: UUID(), rect: CGRect(x: 0, y: 0, width: 200, height: 150), color: .black)], actionName: "Probe")
        editor.flushPendingEdits()
        store.waitForPendingWrites()
        let redacted = (try? Data(contentsOf: saved)) ?? Data()
        check(EditableSnipStore.document(for: saved, flattenedPNG: redacted) == nil, "Editor: a redacted snip must not keep an editable copy")
        let pixel = ImageEncoder.decodeImage(redacted)?.cropping(to: CGRect(x: 60, y: 60, width: 1, height: 1)).flatMap { ImageEncoder.rgba8Bytes(for: $0) }
        check(pixel == [0, 0, 0, 255], "Editor: the redaction did not reach the saved file")

        // Pasted pictures are layers, and dragging one past the edge widens the canvas.
        editor.openDocument(doc, autoSavedURL: nil, copiedChangeCount: nil)
        editor.scrollCanvas?.addImageLayer(picture, imageScale: 4)
        if let canvas = editor.scrollCanvas, let layer = canvas.selectedAnnotation, let window = editor.nsWindow {
            let mid = CGPoint(x: canvas.frame.width / 2, y: canvas.frame.height / 2)
            for (type, x) in [(NSEvent.EventType.leftMouseDown, mid.x), (.leftMouseDragged, mid.x + 90), (.leftMouseUp, mid.x + 90)] {
                let event = NSEvent.mouseEvent(
                    with: type, location: canvas.convert(CGPoint(x: x, y: mid.y), to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                )!
                switch type {
                case .leftMouseDown: canvas.mouseDown(with: event)
                case .leftMouseDragged: canvas.mouseDragged(with: event)
                default: canvas.mouseUp(with: event)
                }
            }
            check(layer.bounds(scaleFactor: 2).width == 200, "Editor: a pasted 4x picture must keep its logical size")
            check(canvas.document?.contentRect == CGRect(x: 0, y: 0, width: 480, height: 300), "Editor: canvas grew to \(String(describing: canvas.document?.contentRect))")
            canvas.duplicateSelection()
            check(canvas.document?.annotations.count == 2, "Editor: duplicate must add a second layer")
        } else {
            failures.append("Editor: pasting did not select a new image layer")
        }
        editor.nsWindow?.close()
        store.waitForPendingWrites()
        try? EditableSnipStore.remove(for: saved)
    }

    /// A saved snip can't lose a redaction to an older window, lose edits to a failed write, or leave the old picture
    /// behind after being replaced.
    func probeSavedSnipSafety() {
        guard let picture = ImageEncoder.makeTestPatternImage(width: 640, height: 480) else { return }
        let arrow = Annotation.shape(id: UUID(), kind: .arrow, start: CGPoint(x: 400, y: 300), end: CGPoint(x: 600, y: 400), color: .red, lineWidthPx: 8, fill: nil)
        let redaction = Annotation.redact(id: UUID(), rect: CGRect(x: 0, y: 0, width: 320, height: 240), color: .black)
        let red: [UInt8] = [220, 48, 42, 255], black: [UInt8] = [0, 0, 0, 255]
        let manager = EditorWindowManager(settings: settings, autoSaveStore: store, clipboardService: clipboardService)
        var replaced: [URL] = []
        store.onFileOverwritten = { manager.fileWasOverwritten($0) }
        store.onFileReplaced = { replaced.append($0); manager.savedSnipWasReplaced($0) }
        var used: [URL] = []
        defer {
            for controller in manager.controllers { controller.askAboutEdits = { _, _ in .alertThirdButtonReturn }; controller.nsWindow?.performClose(nil) }
            store.waitForPendingWrites()
            for url in used { try? EditableSnipStore.remove(for: url) }
        }

        func corner(_ url: URL) -> [UInt8]? {
            (try? Data(contentsOf: url)).flatMap { ImageEncoder.decodeImage($0) }?
                .cropping(to: CGRect(x: 60, y: 60, width: 1, height: 1)).flatMap { ImageEncoder.rgba8Bytes(for: $0) }
        }
        func newSnip() -> URL {
            let url = store.saveInBackground(image: picture, scaleFactor: 1)
            store.waitForPendingWrites()
            used.append(url)
            return url
        }
        func open(_ url: URL) -> EditorWindowController? {
            manager.openRecent(RecentSnipEntry(fileURL: url, pixelWidth: 640, pixelHeight: 480, scaleFactor: 1, createdAt: Date()))
            return manager.controllers.first { $0.isEditing(savedSnip: url) }
        }
        func edit(_ editor: EditorWindowController?, _ annotation: Annotation) {
            editor?.scrollCanvas?.appendExternalAnnotations([annotation.withID(UUID())], actionName: "Probe")
        }
        func close(_ editor: EditorWindowController?, answering answer: NSApplication.ModalResponse? = nil) -> (closed: Bool, asked: [String]) {
            var asked: [String] = []
            guard let editor, let window = editor.nsWindow else { return (false, []) }
            editor.askAboutEdits = { message, _ in asked.append(message); return answer ?? .alertSecondButtonReturn }
            window.performClose(nil)
            store.waitForPendingWrites()
            return (!window.isVisible, asked)
        }
        func hasEditableCopy(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: EditableSnipStore.folder(for: url).path) }

        // 1. One editor per saved snip, by whatever route it is opened.
        let first = newSnip()
        let original = SnipDocument(baseImage: picture, scaleFactor: 1, captureMode: .rectangle)
        let one = open(first)
        let count = manager.controllers.count
        check(one != nil && open(first) === one && manager.controllers.count == count, "Saved snips: opening one twice must reuse its editor")
        manager.openDocument(original, autoSavedURL: first, copiedChangeCount: nil)
        check(manager.controllers.count == count, "Saved snips: the toast must reuse an open editor")
        edit(one, redaction)
        check(close(one).closed && corner(first) == black && !hasEditableCopy(first), "Saved snips: the redaction was not saved cleanly")
        // The toast still holds the capture from before the redaction.
        manager.openDocument(original, autoSavedURL: first, copiedChangeCount: nil)
        let fromToast = manager.controllers.first { $0.isEditing(savedSnip: first) }
        edit(fromToast, arrow)
        check(close(fromToast).closed && corner(first) == black, "Saved snips: the toast's older picture undid a redaction")

        // Another window, or another app, replaces the file while an editor has it open.
        for byAnotherApp in [false, true] {
            let url = newSnip()
            let editor = open(url)
            edit(editor, arrow)
            editor?.flushPendingEdits()
            var redacted = original
            redacted.annotations = [redaction]
            guard let clean = redacted.renderedImage(), let png = ImageEncoder.encodePNG(clean) else { return }
            if byAnotherApp {
                try? ImageEncoder.writeAtomically(png, to: url)
            } else {
                try? store.export(clean, as: .png, quality: 1, scaleFactor: 1, to: url)
            }
            edit(editor, arrow)
            editor?.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
            store.waitForPendingWrites()
            let kept = close(editor)
            check(!kept.closed && kept.asked.count == 1 && editor?.state.isSeparateVersion == true, "Saved snips: edits to a replaced snip must be kept and asked about (\(byAnotherApp), \(kept))")
            check(corner(url) == black, "Saved snips: an older window undid a redaction made elsewhere (\(byAnotherApp))")
            let reopened = open(url)
            check(reopened != nil && reopened !== editor && reopened?.scrollCanvas?.document?.annotations.isEmpty == true, "Saved snips: a replaced snip must open as it is now")
            _ = close(reopened)
            check(close(editor, answering: .alertThirdButtonReturn).closed && corner(url) == black, "Saved snips: discarding the older window changed the file")
        }

        // 3. A failed write keeps the edits, the old picture and its editable copy, and says so.
        let locked = newSnip()
        let folder = locked.deletingLastPathComponent().path
        let editor = open(locked)
        edit(editor, arrow)
        editor?.flushPendingEdits()
        store.waitForPendingWrites()
        let before = try? Data(contentsOf: locked)
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        edit(editor, redaction)
        let refused = close(editor)
        check(!refused.closed && refused.asked.first?.contains(locked.lastPathComponent) == true, "Failed write: closing must warn, got \(refused)")
        check(editor?.state.hasUnsyncedAutoSaveEdits == true, "Failed write: the edits stopped counting as unsaved")
        check(!manager.confirmDiscardingUnsavedEdits(), "Failed write: quitting must be held back too")
        check((try? Data(contentsOf: locked)) == before && before.flatMap { EditableSnipStore.document(for: locked, flattenedPNG: $0) }?.annotations.count == 1, "Failed write: the previous snip and its editable copy must survive")
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        let retried = close(editor)
        check(retried.closed && retried.asked.isEmpty && corner(locked) == black && !hasEditableCopy(locked), "Failed write: retrying after the folder is writable must finish the redaction")

        // 4. Replacing a saved snip through Save As leaves nothing of the old one behind.
        let swapped = newSnip()
        let owner = open(swapped)
        edit(owner, arrow)
        check(close(owner).closed && hasEditableCopy(swapped) && corner(swapped) == red, "Save As: setup failed")
        replaced = []
        var redacted = original
        redacted.annotations = [redaction]
        // The same file by another path, as the open and save panels may give it.
        let alias = outDir.appendingPathComponent("alias")
        try? FileManager.default.createSymbolicLink(at: alias, withDestinationURL: swapped.deletingLastPathComponent())
        if let clean = redacted.renderedImage() {
            try? store.export(clean, as: .png, quality: 1, scaleFactor: 1, to: alias.appendingPathComponent(swapped.lastPathComponent))
        }
        check(corner(swapped) == black && !hasEditableCopy(swapped), "Save As: the old editable picture is still on disk")
        check(replaced.count == 1 && store.recents.first.map { SavedSnipFiles.isSame($0.fileURL, swapped) } == true, "Save As: the Library was not told its picture changed")

        // Clean-up at launch also catches snips something else replaced.
        let foreign = newSnip()
        let last = open(foreign)
        edit(last, arrow)
        check(close(last).closed && hasEditableCopy(foreign), "Clean-up: setup failed")
        if let png = ImageEncoder.encodePNG(picture, scaleFactor: 2) { try? ImageEncoder.writeAtomically(png, to: foreign) }
        EditableSnipStore.prune()
        check(!hasEditableCopy(foreign), "Clean-up: an unusable editable copy was kept")
    }

    /// The Library forgets the picture it had cached for a snip that Save As replaced.
    func probeLibraryThumbnail() async {
        guard let picture = ImageEncoder.makeTestPatternImage(width: 320, height: 240) else { return }
        let url = store.saveInBackground(image: picture, scaleFactor: 1)
        store.waitForPendingWrites()
        let library = LibraryWindowController(autoSaveStore: store)
        store.onFileReplaced = nil
        store.onFileOverwritten = { library.invalidateThumbnail(for: $0) }
        func corner() async -> [UInt8]? {
            try? await Task.sleep(for: .milliseconds(400))
            let thumbnail = library.state.thumbnails.first { SavedSnipFiles.isSame($0.key, url) }?.value
            return thumbnail?.cgImage(forProposedRect: nil, context: nil, hints: nil)?
                .cropping(to: CGRect(x: 40, y: 40, width: 1, height: 1)).flatMap { ImageEncoder.rgba8Bytes(for: $0) }
        }
        library.show()
        let before = await corner()
        let redacted = SnipDocument(
            baseImage: picture, scaleFactor: 1, captureMode: .rectangle,
            annotations: [.redact(id: UUID(), rect: CGRect(x: 0, y: 0, width: 200, height: 200), color: .black)]
        ).renderedImage()
        if let redacted { try? store.export(redacted, as: .png, quality: 1, scaleFactor: 1, to: url) }
        let after = await corner()
        check((before?[0] ?? 0) > 200 && after == [0, 0, 0, 255], "Library: thumbnail went from \(String(describing: before)) to \(String(describing: after))")
        library.window?.close()
        store.onFileOverwritten = nil
    }

    /// Registers two unlikely shortcuts and delivers their Carbon events, checking each reaches its own action.
    func probeHotkeys() {
        let manager = HotkeyManager()
        let mods = UInt32(cmdKey | optionKey | controlKey)
        var fired: [HotkeyAction] = []
        let refused = manager.register([
            .snip: HotkeyCombo(keyCode: UInt32(kVK_F18), carbonModifiers: mods),
            .collect: HotkeyCombo(keyCode: UInt32(kVK_F19), carbonModifiers: mods),
        ]) { fired.append($0) }
        check(refused.isEmpty, "Hotkeys: macOS refused \(refused)")
        for action in [HotkeyAction.collect, .snip] {
            var event: EventRef?
            CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
            var id = EventHotKeyID(signature: 0x534E4950, id: UInt32(HotkeyAction.allCases.firstIndex(of: action)! + 1))
            SetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                MemoryLayout<EventHotKeyID>.size, &id
            )
            SendEventToEventTarget(event, GetApplicationEventTarget())
        }
        check(fired == [.collect, .snip], "Hotkeys: fired \(fired)")
        manager.unregister()
    }

    /// Several snips copied together read back as files, as text paths, and as droppable pictures.
    func probeMultiFileClipboard() {
        guard let picture = ImageEncoder.makeTestPatternImage(width: 64, height: 48),
              let png = ImageEncoder.encodePNG(picture, scaleFactor: 2)
        else { return }
        let files = ["one two.png", "three.png"].map { outDir.appendingPathComponent($0) }
        for file in files { try? ImageEncoder.writeAtomically(png, to: file) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.kmedved.SnippingTool.selftest.files"))
        defer { pasteboard.releaseGlobally() }
        check(clipboardService.copyFiles(files, to: pasteboard), "Clipboard: writing files failed")
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        check(urls?.map(\.lastPathComponent) == ["one two.png", "three.png"], "Clipboard: files read back as \(String(describing: urls))")
        check(pasteboard.string(forType: .string) == files.map(\.path).joined(separator: "\n"), "Clipboard: paths missing from text")
        let images = EditorWindowController.readImages(from: pasteboard)
        check(images.count == 2 && images[0].scale == 2 && images[0].image.width == 64, "Clipboard: dropped files gave \(images.count) picture(s)")
    }

    func probeSnipCommand() async {
        let file = outDir.appendingPathComponent("it's a snip.txt")
        try? Data("hello".utf8).write(to: file)
        let ok = await SnipCommand.run("cat {file}; echo; echo uploading; echo https://example.com/abc", file: file)
        check(ok.exitCode == 0 && ok.output.hasPrefix("hello") && ok.link == "https://example.com/abc", "Command: got \(ok)")
        let bad = await SnipCommand.run("echo nope >&2; false", file: file)
        check(bad.exitCode != 0 && bad.link == nil && bad.errorOutput.contains("nope"), "Command: a failure must be reported, got \(bad)")
    }

    // MARK: - Pictures of our own UI for visual review

    func renderPreviews(scaleFactor: CGFloat) async {
        guard let picture = ImageEncoder.makeTestPatternImage(width: 1200, height: 760) else { return }
        func shoot(_ window: NSWindow?, _ name: String) async {
            guard let window else { return }
            try? await Task.sleep(for: .milliseconds(350))
            await captureEngine.refreshWindowsForIsolatedCapture()
            guard let shot = try? await captureEngine.captureIsolatedWindow(windowID: CGWindowID(window.windowNumber)),
                  let png = ImageEncoder.encodePNG(shot, scaleFactor: scaleFactor)
            else {
                failures.append("Preview: could not capture \(name)")
                return
            }
            try? ImageEncoder.writeAtomically(png, to: outDir.appendingPathComponent("\(name).png"))
        }

        // Overlay with an adjusted selection, drawn over a synthetic screen in an ordinary-level panel.
        let geometry = DisplayGeometry(
            displayID: 9,
            cgBounds: CGGlobalRect(x: 0, y: 0, width: 900, height: 570),
            appKitFrame: AppKitGlobalRect(x: 0, y: 0, width: 900, height: 570),
            scaleFactor: scaleFactor
        )
        let panel = OverlayPanel()
        panel.level = .normal
        panel.setFrame(CGRect(x: 60, y: 60, width: 900, height: 570), display: false)
        let view = OverlayCanvasView(geometry: geometry, pillState: OverlayModePillState(mode: .rectangle))
        panel.contentView = view
        view.beginSession(
            layout: DisplaySpaceLayout(primaryDisplayHeight: 570, displays: [geometry]), mode: .rectangle,
            options: OverlayOptions(), showsPill: true, hideScrimForAlignmentTest: false
        )
        view.show(picture)
        panel.orderFrontRegardless()
        await shoot(panel, "overlay_start")
        view.beginAdjusting(CGRect(x: 220, y: 150, width: 420, height: 240))
        await shoot(panel, "overlay_adjust")
        view.endSession()
        panel.close()

        let settingsWindow = SettingsWindowController(settings: settings, autoSaveStore: store)
        settingsWindow.show()
        try? await Task.sleep(for: .milliseconds(300))
        if let tabs = settingsWindow.nsWindow?.contentView?.firstDescendant(NSTabView.self) {
            for index in 0..<tabs.numberOfTabViewItems {
                tabs.selectTabViewItem(at: index)
                await shoot(settingsWindow.nsWindow, "settings_\(index)")
            }
        } else {
            await shoot(settingsWindow.nsWindow, "settings")
        }
        settingsWindow.nsWindow?.close()

        let toast = ThumbnailToastController()
        toast.show(
            document: SnipDocument(baseImage: picture, scaleFactor: 2, captureMode: .rectangle),
            copiedToClipboard: true, copiedAt1x: false, displayGeometry: nil,
            onOpenEditor: {}, onPin: {}, onCopy1x: {}, onOCR: {}, onSaveAs: {}, onCopyPath: {}, onRunCommand: {}
        )
        await shoot(NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("ToastPanel") }, "toast")
        toast.dismiss()

        let editor = EditorWindowController(settings: settings, autoSaveStore: store, clipboardService: clipboardService)
        let rectID = UUID()
        var doc = SnipDocument(baseImage: picture, scaleFactor: 2, captureMode: .rectangle, annotations: [
            .image(id: UUID(), rect: CGRect(x: 640, y: 60, width: 480, height: 304), image: LayerImage(cgImage: picture)),
            .blur(id: UUID(), rect: CGRect(x: 620, y: 420, width: 520, height: 280), radiusPx: 24),
            .shape(id: rectID, kind: .rectangle, start: CGPoint(x: 90, y: 90), end: CGPoint(x: 420, y: 260), color: .white, lineWidthPx: 8, fill: .purple),
            .text(id: UUID(), origin: CGPoint(x: 120, y: 420), text: "Text on its own color", color: .black, fontSizePx: 44, background: .color(.yellow)),
        ])
        doc.backdrop = BackdropStyle(preset: .custom, customStart: .orange, customEnd: .pink, padding: 1.4, cornerRadiusPt: 24, shadow: 1.5)
        editor.openDocument(doc, autoSavedURL: nil, copiedChangeCount: nil)
        await shoot(editor.nsWindow, "editor_layers")

        let popovers: [(String, (EditorWindowState) -> Void)] = [
            ("popover_backdrop", { $0.showBackdropPopover = true }),
            ("popover_shapes", { $0.shapeFilled = true; $0.activeTool = .rectangle; $0.showShapesPopover = true }),
            ("popover_text", { $0.showTextPopover = true }),
            ("popover_selection", {
                $0.selection = doc.annotations.first { $0.id == rectID }
                $0.hasSelection = true
                $0.showSelectionPopover = true
            }),
        ]
        for (name, open) in popovers {
            editor.state.closeAllPopovers()
            try? await Task.sleep(for: .milliseconds(300))
            open(editor.state)
            try? await Task.sleep(for: .milliseconds(400))
            await shoot(NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }, name)
        }
        editor.state.closeAllPopovers()
        editor.scrollCanvas?.activeTool = .crop
        editor.state.activeTool = .crop
        editor.refreshContextualBar()
        await shoot(editor.nsWindow, "editor_crop")
        editor.nsWindow?.close()
    }
}

private extension NSView {
    func firstDescendant<T: NSView>(_ type: T.Type) -> T? {
        for view in subviews {
            if let match = view as? T ?? view.firstDescendant(type) { return match }
        }
        return nil
    }
}
