import AppKit
import CoreGraphics
import Foundation
import Observation
import SnipCore
import SwiftUI

@Observable
final class EditorWindowState {
    var document: SnipDocument?
    var autoSavedURL: URL?
    var statusText: String = ""
    var copiedBadgeText: String = ""
    var lastWriteChangeCount: Int?
}

private struct EditorTopBarView: View {
    let settings: SettingsStore
    let editorState: EditorWindowState
    let onNewSnip: () -> Void
    let onCopy: () -> Void
    let onCopy1x: () -> Void
    let onSaveAs: () -> Void
    let onRevealFile: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onNewSnip) {
                Label("New", systemImage: "plus")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut("n", modifiers: .command)

            Divider().frame(height: 18)

            // Mode picker
            HStack(spacing: 2) {
                modeButton(.rectangle, symbol: "rectangle.dashed", help: "Rectangle Snip")
                modeButton(.freeform, symbol: "lasso", help: "Freeform Snip")
                modeButton(.window, symbol: "macwindow", help: "Window Snip")
                modeButton(.fullScreen, symbol: "rectangle.inset.filled", help: "Full Screen Snip")
            }
            .padding(2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))

            // Delay picker
            Menu {
                ForEach(SettingsStore.allowedDelays, id: \.self) { sec in
                    Button {
                        settings.delaySeconds = sec
                    } label: {
                        HStack {
                            Text(sec == 0 ? "No delay" : "\(sec) second delay")
                            if settings.delaySeconds == sec {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label(settings.delaySeconds == 0 ? "0s" : "\(settings.delaySeconds)s", systemImage: "timer")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Capture Delay")

            Spacer()

            if editorState.document != nil {
                if !editorState.copiedBadgeText.isEmpty {
                    Text(editorState.copiedBadgeText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                Button(action: onCopy) {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .help("Copy PNG (⌘C)")

                Button(action: onCopy1x) {
                    Text("1×")
                        .font(.system(size: 12, weight: .medium))
                }
                .help("Copy at 1× scale for Slack / Chrome / Docs (⌥⌘C)")

                Button(action: onSaveAs) {
                    Label("Save", systemImage: "square.and.arrow.down")
                }
                .help("Save As… (⌘S)")

                if editorState.autoSavedURL != nil {
                    Button(action: onRevealFile) {
                        Image(systemName: "folder")
                    }
                    .help("Reveal auto-saved file in Finder")
                }
            }

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
            }
            .help("Settings (⌘,)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func modeButton(_ mode: CaptureMode, symbol: String, help: String) -> some View {
        let active = settings.lastCaptureMode == mode
        return Button {
            settings.lastCaptureMode = mode
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.white : Color.primary)
                .frame(width: 28, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? Color.accentColor : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct EditorEmptyStateView: View {
    let settings: SettingsStore
    let autoSaveStore: AutoSaveStore
    let onNewSnip: () -> Void
    let onOpenRecent: (RecentSnipEntry) -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "scissors")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text("Snipping Tool")
                    .font(.title2.weight(.semibold))
                Text("Press \(settings.hotkey.displayString) anywhere or click New to capture your screen.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Button(action: onNewSnip) {
                Label("New Snip (\(settings.hotkey.displayString))", systemImage: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if !autoSaveStore.recents.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Recent Snips")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    VStack(spacing: 4) {
                        ForEach(autoSaveStore.recents.prefix(5)) { entry in
                            Button {
                                onOpenRecent(entry)
                            } label: {
                                HStack {
                                    Image(systemName: "photo")
                                        .foregroundStyle(.secondary)
                                    Text(entry.displayName)
                                        .lineLimit(1)
                                    Spacer()
                                    if entry.pixelWidth > 0 {
                                        Text("\(entry.pixelWidth)×\(entry.pixelHeight)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 380)
                .padding(.top, 8)
            }

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EditorStatusBarView: View {
    let editorState: EditorWindowState

    var body: some View {
        HStack(spacing: 12) {
            if let doc = editorState.document {
                Text("\(doc.baseImage.width) × \(doc.baseImage.height) px  (\(String(format: "%.0f", doc.scaleFactor))×)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let url = editorState.autoSavedURL {
                    Text("Saved: \(url.lastPathComponent)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Text("Ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !editorState.statusText.isEmpty {
                Text(editorState.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// Phase 1 image preview inside NSScrollView (replaced by full interactive annotation canvas in Phase 2).
private final class CheckerboardImageCanvasView: NSView {
    private let imageLayer = CALayer()
    private let checkerLayer = CALayer()
    private var currentImage: CGImage?
    private var currentScale: CGFloat = 1.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        checkerLayer.backgroundColor = Self.makeCheckerPatternColor().cgColor
        checkerLayer.cornerRadius = 4
        checkerLayer.masksToBounds = true
        checkerLayer.shadowColor = NSColor.black.cgColor
        checkerLayer.shadowOpacity = 0.25
        checkerLayer.shadowRadius = 10
        checkerLayer.shadowOffset = CGSize(width: 0, height: -2)
        layer?.addSublayer(checkerLayer)

        imageLayer.contentsGravity = .resizeAspect
        checkerLayer.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    func display(image: CGImage?, scaleFactor: CGFloat) {
        currentImage = image
        currentScale = max(1.0, scaleFactor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        imageLayer.contentsScale = currentScale
        checkerLayer.isHidden = (image == nil)
        CATransaction.commit()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let image = currentImage else { return }
        let pad: CGFloat = 24
        let availW = max(1, bounds.width - pad * 2)
        let availH = max(1, bounds.height - pad * 2)
        let logicalW = CGFloat(image.width) / currentScale
        let logicalH = CGFloat(image.height) / currentScale
        let fitScale = min(1.0, min(availW / max(1, logicalW), availH / max(1, logicalH)))
        let drawW = (logicalW * fitScale).rounded()
        let drawH = (logicalH * fitScale).rounded()
        let originX = ((bounds.width - drawW) / 2.0).rounded()
        let originY = ((bounds.height - drawH) / 2.0).rounded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        checkerLayer.frame = CGRect(x: originX, y: originY, width: drawW, height: drawH)
        imageLayer.frame = checkerLayer.bounds
        CATransaction.commit()
    }

    private static func makeCheckerPatternColor() -> NSColor {
        let tile = 16
        let img = NSImage(size: NSSize(width: tile, height: tile), flipped: false) { rect in
            NSColor(calibratedWhite: 0.92, alpha: 1).setFill()
            rect.fill()
            NSColor(calibratedWhite: 0.80, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: tile / 2, height: tile / 2).fill()
            NSRect(x: tile / 2, y: tile / 2, width: tile / 2, height: tile / 2).fill()
            return true
        }
        return NSColor(patternImage: img)
    }
}

/// Merged main/editor window controller (empty state when no snip is loaded, editor when loaded).
final class EditorWindowController: NSObject, NSWindowDelegate {
    let state = EditorWindowState()
    private let settings: SettingsStore
    private let autoSaveStore: AutoSaveStore
    private let clipboardService: ClipboardService
    private var window: NSWindow?
    private var emptyHost: NSHostingView<EditorEmptyStateView>?
    private var canvasView: CheckerboardImageCanvasView?

    var onRequestNewSnip: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    var isVisible: Bool { window?.isVisible == true }

    init(settings: SettingsStore, autoSaveStore: AutoSaveStore, clipboardService: ClipboardService) {
        self.settings = settings
        self.autoSaveStore = autoSaveStore
        self.clipboardService = clipboardService
        super.init()
    }

    func showEmptyOrCurrent() {
        ensureWindow()
        updateContentVisibility()
        showAndActivate()
    }

    func openDocument(_ document: SnipDocument, autoSavedURL: URL?, copiedChangeCount: Int?) {
        ensureWindow()
        state.document = document
        state.autoSavedURL = autoSavedURL
        state.lastWriteChangeCount = copiedChangeCount
        state.copiedBadgeText = copiedChangeCount != nil ? "Copied ✓" : ""
        state.statusText = ""
        canvasView?.display(image: document.baseImage, scaleFactor: document.scaleFactor)
        updateContentVisibility()
        window?.title = autoSavedURL?.deletingPathExtension().lastPathComponent ?? "Snipping Tool"
        showAndActivate()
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

    func copyCurrent(downscaleTo1x: Bool) {
        guard let doc = state.document else { return }
        let receipt = clipboardService.copyImage(
            doc.baseImage,
            scaleFactor: doc.scaleFactor,
            downscaleTo1x: downscaleTo1x
        )
        state.lastWriteChangeCount = receipt.changeCount
        state.copiedBadgeText = downscaleTo1x ? "Copied (1×) ✓" : "Copied ✓"
    }

    func saveCurrentAs() {
        guard let doc = state.document else { return }
        if let saved = autoSaveStore.presentSaveAsPanel(
            for: doc.baseImage,
            scaleFactor: doc.scaleFactor,
            suggestedDate: doc.createdAt,
            attachedTo: window
        ) {
            state.statusText = "Exported to \(saved.lastPathComponent)"
        }
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChanged?(false)
    }

    private func showAndActivate() {
        onVisibilityChanged?(true)
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        // Activate on next run-loop turn so macOS displays our main menu cleanly right after .regular promotion.
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func ensureWindow() {
        guard window == nil else { return }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 560, height: 400)
        win.title = "Snipping Tool"
        win.tabbingMode = .preferred
        win.isReleasedWhenClosed = false
        win.delegate = self

        let root = NSView(frame: win.contentLayoutRect)
        root.autoresizingMask = [.width, .height]

        let topBar = NSHostingView(
            rootView: EditorTopBarView(
                settings: settings,
                editorState: state,
                onNewSnip: { [weak self] in self?.onRequestNewSnip?() },
                onCopy: { [weak self] in self?.copyCurrent(downscaleTo1x: self?.settings.copyAt1x ?? false) },
                onCopy1x: { [weak self] in self?.copyCurrent(downscaleTo1x: true) },
                onSaveAs: { [weak self] in self?.saveCurrentAs() },
                onRevealFile: { [weak self] in
                    if let url = self?.state.autoSavedURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                },
                onOpenSettings: { [weak self] in self?.onOpenSettings?() }
            )
        )
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let topSep = NSBox()
        topSep.boxType = .separator
        topSep.translatesAutoresizingMaskIntoConstraints = false

        let centerContainer = NSView()
        centerContainer.translatesAutoresizingMaskIntoConstraints = false

        let canvas = CheckerboardImageCanvasView(frame: .zero)
        canvas.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(canvas)
        self.canvasView = canvas

        let empty = NSHostingView(
            rootView: EditorEmptyStateView(
                settings: settings,
                autoSaveStore: autoSaveStore,
                onNewSnip: { [weak self] in self?.onRequestNewSnip?() },
                onOpenRecent: { [weak self] entry in self?.openRecent(entry) }
            )
        )
        empty.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(empty)
        self.emptyHost = empty

        let bottomSep = NSBox()
        bottomSep.boxType = .separator
        bottomSep.translatesAutoresizingMaskIntoConstraints = false

        let statusBar = NSHostingView(rootView: EditorStatusBarView(editorState: state))
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(topBar)
        root.addSubview(topSep)
        root.addSubview(centerContainer)
        root.addSubview(bottomSep)
        root.addSubview(statusBar)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            topSep.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            topSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            centerContainer.topAnchor.constraint(equalTo: topSep.bottomAnchor),
            centerContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            centerContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            centerContainer.bottomAnchor.constraint(equalTo: bottomSep.topAnchor),

            canvas.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: centerContainer.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor),
            canvas.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor),

            empty.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            empty.leadingAnchor.constraint(equalTo: centerContainer.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor),
            empty.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor),

            bottomSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomSep.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        win.contentView = root
        win.center()
        self.window = win
    }

    private func updateContentVisibility() {
        let hasDoc = state.document != nil
        canvasView?.isHidden = !hasDoc
        emptyHost?.isHidden = hasDoc
    }
}
