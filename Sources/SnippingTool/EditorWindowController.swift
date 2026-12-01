import AppKit
import CoreGraphics
import Foundation
import Observation
import SnipCore
import SwiftUI
import UniformTypeIdentifiers

@Observable
final class EditorWindowState {
    var hasDocument: Bool = false
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0
    var scaleFactor: CGFloat = 1.0
    var autoSavedURL: URL?
    var statusText: String = ""
    var copiedBadgeText: String = ""
    var isDirtySinceLastCopy: Bool = false
    var lastWriteChangeCount: Int?
    var canUndo: Bool = false
    var canRedo: Bool = false
    var zoomPercent: Int = 100

    var activeTool: EditorTool = .pen
    var strokeColor: SRGBColor = .red
    var highlighterColor: SRGBColor = .yellow
    var strokeSizePreset: Int = 1 // 0 = S, 1 = M, 2 = L
    var shapeFilled: Bool = false
    var textHasBackdrop: Bool = true
    var isCropping: Bool = false
    var hasSelection: Bool = false
    var isBusyOCR: Bool = false
    var sampledColorHex: String?
}

/// Draggable PNG file handle in the Editor toolbar so users can drag the flattened annotated snip
/// straight into Slack, Finder, Mail, or Chrome.
private final class EditorDragHandleNSView: NSView, NSDraggingSource {
    var imageProvider: (() -> (CGImage, CGFloat, Date)?)?
    private var activePromise: PNGFilePromiseDelegate?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor

        let icon = NSImageView(frame: NSRect(x: 6, y: 4, width: 14, height: 14))
        icon.image = NSImage(systemSymbolName: "hand.draw", accessibilityDescription: "Drag PNG")
        icon.contentTintColor = .secondaryLabelColor
        addSubview(icon)

        let label = NSTextField(labelWithString: "Drag PNG")
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.frame = NSRect(x: 22, y: 4, width: 58, height: 15)
        addSubview(label)
        toolTip = "Drag to drop this flattened PNG directly into Slack, Mail, or Finder"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let (image, scale, date) = imageProvider?() else { return }
        let filename = AutoSaveStore.makeTimestampFilename(for: date, ext: "png")
        let delegate = PNGFilePromiseDelegate(image: image, scaleFactor: scale, suggestedFilename: filename)
        activePromise = delegate

        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
        let item = NSDraggingItem(pasteboardWriter: provider)
        let aspect = CGFloat(image.width) / max(1, CGFloat(image.height))
        let previewH: CGFloat = 64
        let previewSize = NSSize(width: min(140, max(44, previewH * aspect)), height: previewH)
        let preview = NSImage(cgImage: image, size: previewSize)
        item.setDraggingFrame(NSRect(origin: .zero, size: previewSize), contents: preview)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

private struct EditorDragHandleRepresentable: NSViewRepresentable {
    let imageProvider: () -> (CGImage, CGFloat, Date)?

    func makeNSView(context: Context) -> EditorDragHandleNSView {
        let v = EditorDragHandleNSView(frame: NSRect(x: 0, y: 0, width: 84, height: 24))
        v.imageProvider = imageProvider
        return v
    }

    func updateNSView(_ nsView: EditorDragHandleNSView, context: Context) {
        nsView.imageProvider = imageProvider
    }
}

private struct EditorTopBarView: View {
    let settings: SettingsStore
    let editorState: EditorWindowState
    let onNewSnip: () -> Void
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onCopyAllText: () -> Void
    let onToggleLiveText: () -> Void
    let onQuickRedact: () -> Void
    let onShare: () -> Void
    let onCopy: () -> Void
    let onCopy1x: () -> Void
    let onSaveAs: () -> Void
    let onOpenSettings: () -> Void
    let dragImageProvider: () -> (CGImage, CGFloat, Date)?

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onNewSnip) {
                Label("New", systemImage: "plus")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)

            HStack(spacing: 2) {
                modeButton(.rectangle, symbol: "rectangle.dashed", help: "Rectangle Snip")
                modeButton(.freeform, symbol: "lasso", help: "Freeform Snip")
                modeButton(.window, symbol: "macwindow", help: "Window Snip")
                modeButton(.fullScreen, symbol: "rectangle.inset.filled", help: "Full Screen Snip")
            }
            .padding(2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))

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

            if editorState.hasDocument {
                Divider().frame(height: 18)

                Button(action: onUndo) {
                    Image(systemName: "arrow.uturn.backward")
                }
                .disabled(!editorState.canUndo)
                .help("Undo (⌘Z)")

                Button(action: onRedo) {
                    Image(systemName: "arrow.uturn.forward")
                }
                .disabled(!editorState.canRedo)
                .help("Redo (⇧⌘Z)")

                Divider().frame(height: 18)

                // Text Actions & Smart Tools
                Button(action: onCopyAllText) {
                    Label("Copy Text", systemImage: "text.viewfinder")
                        .font(.system(size: 12))
                }
                .disabled(editorState.isBusyOCR)
                .help("Extract and copy all text from this snip (OCR)")

                Button(action: onToggleLiveText) {
                    Image(systemName: "text.cursor")
                        .foregroundStyle(editorState.activeTool == .liveText ? Color.white : Color.primary)
                        .frame(width: 24, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(editorState.activeTool == .liveText ? Color.accentColor : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .disabled(editorState.isBusyOCR)
                .help("Live Text Mode — select & copy specific words directly on the snip")

                Button(action: onQuickRedact) {
                    Label("Quick Redact", systemImage: "eye.slash")
                        .font(.system(size: 12))
                }
                .disabled(editorState.isBusyOCR)
                .help("Automatically redact detected emails, phone numbers, and URLs")
            }

            Spacer()

            if editorState.hasDocument {
                if !editorState.copiedBadgeText.isEmpty {
                    Text(editorState.copiedBadgeText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(editorState.isDirtySinceLastCopy ? .orange : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                EditorDragHandleRepresentable(imageProvider: dragImageProvider)
                    .frame(width: 84, height: 24)

                Button(action: onCopy) {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .help("Copy PNG (⌘C)")

                Button(action: onCopy1x) {
                    Text("1×")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .help("Copy at 1× logical scale for Slack / Web / Docs (⌥⌘C)")

                Button(action: onSaveAs) {
                    Image(systemName: "square.and.arrow.down")
                }
                .help("Save As… (⌘S)")

                Button(action: onShare) {
                    Image(systemName: "square.and.arrow.up")
                }
                .help("Share…")
            }

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
            }
            .help("Settings (⌘,)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func modeButton(_ mode: CaptureMode, symbol: String, help: String) -> some View {
        let active = settings.lastCaptureMode == mode
        return Button {
            settings.lastCaptureMode = mode
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.white : Color.primary)
                .frame(width: 26, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? Color.accentColor : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct EditorMarkupBarView: View {
    let editorState: EditorWindowState
    let onSelectTool: (EditorTool) -> Void
    let onSelectColor: (SRGBColor) -> Void
    let onSelectSize: (Int) -> Void
    let onToggleFill: () -> Void
    let onEraseAllInk: () -> Void
    let onDeleteSelected: () -> Void
    let onApplyCrop: () -> Void
    let onCancelCrop: () -> Void
    let onScreenColorSampler: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // Core markup tools
            HStack(spacing: 2) {
                toolButton(.select, symbol: "cursorarrow", help: "Select / Move / Resize")
                toolButton(.pen, symbol: "pencil.tip", help: "Ballpoint Pen")
                toolButton(.highlighter, symbol: "highlighter", help: "Highlighter (straight line; hold ⌥ for freehand)")
                toolButton(.eraser, symbol: "eraser", help: "Stroke Eraser (does not remove redactions)")
            }

            Divider().frame(height: 16)

            // Shapes, Text, Redact, Crop, Eyedropper
            HStack(spacing: 2) {
                toolButton(.arrow, symbol: "arrow.up.right", help: "Arrow (hold ⇧ for 45°)")
                toolButton(.line, symbol: "line.diagonal", help: "Line (hold ⇧ for 45°)")
                toolButton(.rectangle, symbol: "rectangle", help: "Rectangle (⇧ square, ⌥ from center)")
                toolButton(.ellipse, symbol: "circle", help: "Ellipse (⇧ circle, ⌥ from center)")
                toolButton(.text, symbol: "textformat", help: "Text (⌘Return to commit)")
                toolButton(.redact, symbol: "rectangle.fill", help: "Solid Black Redact")
                toolButton(.crop, symbol: "crop", help: "Crop (Return to apply, Esc to cancel)")
                toolButton(.eyedropper, symbol: "eyedropper", help: "Eyedropper — sample HEX color from snip")
            }

            Divider().frame(height: 16)

            if editorState.isCropping {
                Button("Apply Crop", action: onApplyCrop)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Cancel", action: onCancelCrop)
                    .controlSize(.small)
            } else if editorState.activeTool == .eyedropper {
                Button("Pick Anywhere on Screen…", action: onScreenColorSampler)
                    .controlSize(.small)
                if let hex = editorState.sampledColorHex {
                    Text("Copied \(hex)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            } else {
                // Contextual color palette
                let palette = editorState.activeTool == .highlighter
                    ? SRGBColor.highlighterPalette
                    : SRGBColor.penPalette
                let activeColor = editorState.activeTool == .highlighter
                    ? editorState.highlighterColor
                    : editorState.strokeColor

                HStack(spacing: 5) {
                    ForEach(palette, id: \.self) { swatch in
                        let selected = (swatch == activeColor)
                        Button {
                            onSelectColor(swatch)
                        } label: {
                            Circle()
                                .fill(Color(cgColor: swatch.cgColor))
                                .frame(width: 15, height: 15)
                                .overlay(
                                    Circle()
                                        .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.28), lineWidth: selected ? 2.5 : 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider().frame(height: 16)

                // Size selector S / M / L
                HStack(spacing: 2) {
                    sizeButton(0, label: "S")
                    sizeButton(1, label: "M")
                    sizeButton(2, label: "L")
                }

                if editorState.activeTool == .rectangle || editorState.activeTool == .ellipse {
                    Button(action: onToggleFill) {
                        Image(systemName: editorState.shapeFilled ? "square.fill" : "square")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Toggle Filled Shape")
                } else if editorState.activeTool == .text {
                    Button(action: onToggleFill) {
                        Text(editorState.textHasBackdrop ? "Pill On" : "Pill Off")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Toggle contrasting pill background behind text")
                }

                if editorState.activeTool == .eraser {
                    Button("Erase All Ink", action: onEraseAllInk)
                        .controlSize(.small)
                        .help("Remove all strokes, shapes, and text (keeps redactions)")
                }

                if editorState.hasSelection {
                    Button(action: onDeleteSelected) {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                    .help("Delete Selected Annotation (⌫)")
                }
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func toolButton(_ tool: EditorTool, symbol: String, help: String) -> some View {
        let active = editorState.activeTool == tool
        return Button {
            onSelectTool(tool)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.white : Color.primary)
                .frame(width: 28, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(active ? Color.accentColor : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func sizeButton(_ preset: Int, label: String) -> some View {
        let active = editorState.strokeSizePreset == preset
        return Button {
            onSelectSize(preset)
        } label: {
            Text(label)
                .font(.system(size: 11, weight: active ? .bold : .regular))
                .foregroundStyle(active ? Color.white : Color.primary)
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(active ? Color.accentColor : Color.primary.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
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
    let onZoomOut: () -> Void
    let onZoomFit: () -> Void
    let onZoom100: () -> Void
    let onZoomIn: () -> Void
    let onRevealFile: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if editorState.hasDocument {
                Text("\(editorState.pixelWidth) × \(editorState.pixelHeight) px  (\(String(format: "%.0f", editorState.scaleFactor))×)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                if let url = editorState.autoSavedURL {
                    Button {
                        onRevealFile()
                    } label: {
                        Label(url.lastPathComponent, systemImage: "folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Reveal in Finder")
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
                    .lineLimit(1)
            }

            if editorState.hasDocument {
                HStack(spacing: 4) {
                    Button(action: onZoomOut) { Image(systemName: "minus.magnifyingglass") }
                        .buttonStyle(.plain)
                        .help("Zoom Out (⌘-)")
                    Button("\(editorState.zoomPercent)%", action: onZoom100)
                        .buttonStyle(.plain)
                        .font(.caption.monospacedDigit())
                        .frame(minWidth: 38)
                        .help("Actual Size 100% (⌘1)")
                    Button("Fit", action: onZoomFit)
                        .buttonStyle(.plain)
                        .font(.caption)
                        .help("Fit to Window (⌘0)")
                    Button(action: onZoomIn) { Image(systemName: "plus.magnifyingglass") }
                        .buttonStyle(.plain)
                        .help("Zoom In (⌘+)")
                }
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

/// Merged main/editor window controller with full Phase 2+3 markup, crop, OCR, Live Text,
/// Quick Redact, Eyedropper, Share, Drag-out, and conditional resign-active/close auto-copy.
final class EditorWindowController: NSObject, NSWindowDelegate {
    let state = EditorWindowState()
    private let settings: SettingsStore
    private let autoSaveStore: AutoSaveStore
    private let clipboardService: ClipboardService
    private let ocrService = TextRecognitionService()
    private var window: NSWindow?
    private var emptyHost: NSHostingView<EditorEmptyStateView>?
    private var markupHost: NSHostingView<EditorMarkupBarView>?
    private var markupSep: NSBox?
    private var scrollView: EditorCanvasScrollView?

    var onRequestNewSnip: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    var onClosed: ((EditorWindowController) -> Void)?

    var isVisible: Bool { window?.isVisible == true }
    var nsWindow: NSWindow? { window }

    func prepareWindowForTabbing() -> NSWindow {
        ensureWindow()
        return window!
    }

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
        window?.undoManager?.removeAllActions()
        state.autoSavedURL = autoSavedURL
        state.lastWriteChangeCount = copiedChangeCount
        state.isDirtySinceLastCopy = false
        state.copiedBadgeText = copiedChangeCount != nil ? "Copied ✓" : ""
        state.statusText = ""
        state.sampledColorHex = nil
        state.activeTool = .pen
        state.isCropping = false
        state.hasSelection = false

        scrollView?.canvasView.activeTool = .pen
        applyToolSettingsToCanvas()
        scrollView?.canvasView.loadDocument(document)
        syncStateFromCanvas(isUserEdit: false)
        updateContentVisibility()
        window?.title = autoSavedURL?.deletingPathExtension().lastPathComponent ?? "Snipping Tool"
        showAndActivate()

        DispatchQueue.main.async { [weak self] in
            self?.scrollView?.zoomToFit()
        }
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

    // MARK: - Actions

    func copyCurrent(downscaleTo1x: Bool) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let rendered = currentFlattenedImage(), let doc = scrollView?.canvasView.document else { return }
        let receipt = clipboardService.copyImage(
            rendered,
            scaleFactor: doc.scaleFactor,
            downscaleTo1x: downscaleTo1x
        )
        state.lastWriteChangeCount = receipt.changeCount
        state.isDirtySinceLastCopy = false
        state.copiedBadgeText = downscaleTo1x ? "Copied (1×) ✓" : "Copied ✓"
    }

    func saveCurrentAs() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let rendered = currentFlattenedImage(), let doc = scrollView?.canvasView.document else { return }
        if let saved = autoSaveStore.presentSaveAsPanel(
            for: rendered,
            scaleFactor: doc.scaleFactor,
            suggestedDate: doc.createdAt,
            attachedTo: window
        ) {
            state.statusText = "Exported \(saved.lastPathComponent)"
        }
    }

    func performUndo() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        window?.undoManager?.undo()
    }

    func performRedo() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        window?.undoManager?.redo()
    }

    func zoomIn() {
        guard let sv = scrollView else { return }
        sv.setZoom(sv.magnification * 1.25)
    }

    func zoomOut() {
        guard let sv = scrollView else { return }
        sv.setZoom(sv.magnification / 1.25)
    }

    func zoomToFit() {
        scrollView?.zoomToFit()
    }

    func zoomActualSize() {
        scrollView?.setZoom(1.0)
    }

    // MARK: - OCR, Live Text, Quick Redact, Eyedropper & Share

    func copyAllText() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage() else { return }
        state.isBusyOCR = true
        state.statusText = "Recognizing text…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isBusyOCR = false }
            do {
                let text = try await self.ocrService.extractTranscript(from: flattened)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self.state.statusText = "Copied \(text.count) characters of text"
            } catch {
                self.state.statusText = error.localizedDescription
            }
        }
    }

    func toggleLiveTextMode() {
        guard let canvas = scrollView?.canvasView else { return }
        if state.activeTool == .liveText {
            selectTool(.select)
            state.statusText = ""
            return
        }
        canvas.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage() else { return }
        state.isBusyOCR = true
        state.statusText = "Enabling Live Text…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isBusyOCR = false }
            do {
                let analysis = try await self.ocrService.analyzeForLiveText(flattened)
                self.selectTool(.liveText)
                self.scrollView?.canvasView.setLiveTextAnalysis(analysis)
                self.state.statusText = "Live Text active — drag over text to select & copy"
            } catch {
                self.state.statusText = error.localizedDescription
            }
        }
    }

    func runQuickRedact() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage(), let doc = scrollView?.canvasView.document else { return }
        let cropOrigin = doc.cropRect?.rect.origin ?? .zero
        state.isBusyOCR = true
        state.statusText = "Scanning for emails, phones & URLs…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isBusyOCR = false }
            do {
                let rects = try await self.ocrService.detectQuickRedactRects(in: flattened, cropOrigin: cropOrigin)
                if rects.isEmpty {
                    self.state.statusText = "No emails, phone numbers, or URLs detected"
                } else {
                    let redactions = rects.map { Annotation.redact(id: UUID(), rect: $0, color: .black) }
                    self.scrollView?.canvasView.appendExternalAnnotations(redactions, actionName: "Quick Redact")
                    self.state.statusText = "Redacted \(redactions.count) item(s) — ⌘Z to undo"
                }
            } catch {
                self.state.statusText = error.localizedDescription
            }
        }
    }

    func launchScreenColorSampler() {
        let sampler = NSColorSampler()
        sampler.show { [weak self] selectedColor in
            Task { @MainActor in
                guard let self, let srgbColor = selectedColor?.usingColorSpace(.sRGB) else { return }
                let r = Int((srgbColor.redComponent * 255).rounded())
                let g = Int((srgbColor.greenComponent * 255).rounded())
                let b = Int((srgbColor.blueComponent * 255).rounded())
                let hex = String(format: "#%02X%02X%02X", r, g, b)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hex, forType: .string)
                self.state.sampledColorHex = hex
                self.state.statusText = "Picked \(hex) (copied)"
            }
        }
    }

    func presentShareSheet() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let rendered = currentFlattenedImage(),
              let doc = scrollView?.canvasView.document,
              let contentView = window?.contentView
        else { return }

        let nsImg = NSImage(
            cgImage: rendered,
            size: NSSize(
                width: CGFloat(rendered.width) / max(1, doc.scaleFactor),
                height: CGFloat(rendered.height) / max(1, doc.scaleFactor)
            )
        )
        let picker = NSSharingServicePicker(items: [nsImg])
        let anchor = NSRect(x: contentView.bounds.maxX - 90, y: contentView.bounds.maxY - 36, width: 20, height: 20)
        picker.show(relativeTo: anchor, of: contentView, preferredEdge: .minY)
    }

    // MARK: - Window Delegate & Conditional Auto-Copy

    func windowDidResignKey(_ notification: Notification) {
        autoRecopyIfStillOwner()
    }

    func windowWillClose(_ notification: Notification) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        autoRecopyIfStillOwner()
        onVisibilityChanged?(false)
        onClosed?(self)
    }

    /// Re-copies annotated flattened image when the Editor resigns active or closes ONLY IF
    /// the document was modified since last copy AND the general clipboard still holds our
    /// last write (checked purely via `changeCount` — never reads clipboard contents).
    private func autoRecopyIfStillOwner() {
        guard state.isDirtySinceLastCopy,
              let expectedCount = state.lastWriteChangeCount,
              NSPasteboard.general.changeCount == expectedCount,
              let rendered = currentFlattenedImage(),
              let doc = scrollView?.canvasView.document
        else {
            return
        }
        let receipt = clipboardService.copyImage(
            rendered,
            scaleFactor: doc.scaleFactor,
            downscaleTo1x: settings.copyAt1x
        )
        state.lastWriteChangeCount = receipt.changeCount
        state.isDirtySinceLastCopy = false
        state.copiedBadgeText = settings.copyAt1x ? "Copied (1×) ✓" : "Copied ✓"
    }

    // MARK: - Tool Wiring

    private func selectTool(_ tool: EditorTool) {
        state.activeTool = tool
        scrollView?.canvasView.activeTool = tool
        applyToolSettingsToCanvas()
    }

    private func applyToolSettingsToCanvas() {
        guard let canvas = scrollView?.canvasView else { return }
        canvas.strokeColor = state.strokeColor
        canvas.highlighterColor = state.highlighterColor
        canvas.shapeFilled = state.shapeFilled
        canvas.textHasBackdrop = state.textHasBackdrop
        switch state.strokeSizePreset {
        case 0:
            canvas.strokeWidthPt = 2.0
            canvas.highlighterWidthPt = 12.0
            canvas.textFontSizePt = 14.0
        case 2:
            canvas.strokeWidthPt = 6.5
            canvas.highlighterWidthPt = 26.0
            canvas.textFontSizePt = 26.0
        default:
            canvas.strokeWidthPt = 3.5
            canvas.highlighterWidthPt = 18.0
            canvas.textFontSizePt = 18.0
        }
    }

    private func currentFlattenedImage() -> CGImage? {
        guard let canvas = scrollView?.canvasView, let doc = canvas.document else { return nil }
        if canvas.activeTool == .crop {
            return DocumentRenderer.render(doc)
        }
        return canvas.renderedComposite ?? DocumentRenderer.render(doc)
    }

    private func syncStateFromCanvas(isUserEdit: Bool) {
        guard let canvas = scrollView?.canvasView, let doc = canvas.document else {
            state.hasDocument = false
            return
        }
        state.hasDocument = true
        let size = doc.pixelSize
        state.pixelWidth = Int(size.width)
        state.pixelHeight = Int(size.height)
        state.scaleFactor = doc.scaleFactor
        state.canUndo = window?.undoManager?.canUndo ?? false
        state.canRedo = window?.undoManager?.canRedo ?? false
        if isUserEdit {
            state.isDirtySinceLastCopy = true
            state.copiedBadgeText = "Edited · ⌘C to copy"
        }
    }

    private func showAndActivate() {
        onVisibilityChanged?(true)
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func ensureWindow() {
        guard window == nil else { return }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 720, height: 460)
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
                onUndo: { [weak self] in self?.performUndo() },
                onRedo: { [weak self] in self?.performRedo() },
                onCopyAllText: { [weak self] in self?.copyAllText() },
                onToggleLiveText: { [weak self] in self?.toggleLiveTextMode() },
                onQuickRedact: { [weak self] in self?.runQuickRedact() },
                onShare: { [weak self] in self?.presentShareSheet() },
                onCopy: { [weak self] in self?.copyCurrent(downscaleTo1x: self?.settings.copyAt1x ?? false) },
                onCopy1x: { [weak self] in self?.copyCurrent(downscaleTo1x: true) },
                onSaveAs: { [weak self] in self?.saveCurrentAs() },
                onOpenSettings: { [weak self] in self?.onOpenSettings?() },
                dragImageProvider: { [weak self] in
                    guard let self,
                          let img = self.currentFlattenedImage(),
                          let doc = self.scrollView?.canvasView.document
                    else { return nil }
                    return (img, doc.scaleFactor, doc.createdAt)
                }
            )
        )
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let topSep = NSBox()
        topSep.boxType = .separator
        topSep.translatesAutoresizingMaskIntoConstraints = false

        let markupBar = NSHostingView(
            rootView: EditorMarkupBarView(
                editorState: state,
                onSelectTool: { [weak self] tool in self?.selectTool(tool) },
                onSelectColor: { [weak self] color in
                    guard let self else { return }
                    if self.state.activeTool == .highlighter {
                        self.state.highlighterColor = color
                    } else {
                        self.state.strokeColor = color
                    }
                    self.applyToolSettingsToCanvas()
                },
                onSelectSize: { [weak self] preset in
                    self?.state.strokeSizePreset = preset
                    self?.applyToolSettingsToCanvas()
                },
                onToggleFill: { [weak self] in
                    guard let self else { return }
                    if self.state.activeTool == .text {
                        self.state.textHasBackdrop.toggle()
                    } else {
                        self.state.shapeFilled.toggle()
                    }
                    self.applyToolSettingsToCanvas()
                },
                onEraseAllInk: { [weak self] in self?.scrollView?.canvasView.eraseAllInkAndShapes() },
                onDeleteSelected: { [weak self] in self?.scrollView?.canvasView.deleteSelectedAnnotation() },
                onApplyCrop: { [weak self] in
                    self?.scrollView?.canvasView.applyCrop()
                    self?.state.activeTool = .select
                },
                onCancelCrop: { [weak self] in
                    self?.scrollView?.canvasView.cancelCropSession()
                    self?.selectTool(.select)
                },
                onScreenColorSampler: { [weak self] in self?.launchScreenColorSampler() }
            )
        )
        markupBar.translatesAutoresizingMaskIntoConstraints = false
        self.markupHost = markupBar

        let mSep = NSBox()
        mSep.boxType = .separator
        mSep.translatesAutoresizingMaskIntoConstraints = false
        self.markupSep = mSep

        let centerContainer = NSView()
        centerContainer.translatesAutoresizingMaskIntoConstraints = false

        let sv = EditorCanvasScrollView(frame: .zero)
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.onZoomChanged = { [weak self] mag in
            self?.state.zoomPercent = Int((mag * 100.0).rounded())
        }
        sv.canvasView.onDocumentChanged = { [weak self] isUserEdit in
            self?.syncStateFromCanvas(isUserEdit: isUserEdit)
        }
        sv.canvasView.onSelectionChanged = { [weak self] selID in
            self?.state.hasSelection = (selID != nil)
        }
        sv.canvasView.onCropStateChanged = { [weak self] cropping in
            self?.state.isCropping = cropping
        }
        sv.canvasView.onEyedropperSampled = { [weak self] _, hex in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hex, forType: .string)
            self?.state.sampledColorHex = hex
            self?.state.statusText = "Sampled \(hex) (copied)"
        }
        centerContainer.addSubview(sv)
        self.scrollView = sv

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

        let statusBar = NSHostingView(
            rootView: EditorStatusBarView(
                editorState: state,
                onZoomOut: { [weak self] in self?.zoomOut() },
                onZoomFit: { [weak self] in self?.zoomToFit() },
                onZoom100: { [weak self] in self?.zoomActualSize() },
                onZoomIn: { [weak self] in self?.zoomIn() },
                onRevealFile: { [weak self] in
                    if let url = self?.state.autoSavedURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            )
        )
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        let topStack = NSStackView(views: [topBar, topSep, markupBar, mSep])
        topStack.orientation = .vertical
        topStack.spacing = 0
        topStack.alignment = .leading
        topStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(topStack)
        root.addSubview(centerContainer)
        root.addSubview(bottomSep)
        root.addSubview(statusBar)

        NSLayoutConstraint.activate([
            topStack.topAnchor.constraint(equalTo: root.topAnchor),
            topStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.widthAnchor.constraint(equalTo: topStack.widthAnchor),
            topSep.widthAnchor.constraint(equalTo: topStack.widthAnchor),
            markupBar.widthAnchor.constraint(equalTo: topStack.widthAnchor),
            mSep.widthAnchor.constraint(equalTo: topStack.widthAnchor),

            centerContainer.topAnchor.constraint(equalTo: topStack.bottomAnchor),
            centerContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            centerContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            centerContainer.bottomAnchor.constraint(equalTo: bottomSep.topAnchor),

            sv.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            sv.leadingAnchor.constraint(equalTo: centerContainer.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor),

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
        let hasDoc = state.hasDocument
        scrollView?.isHidden = !hasDoc
        emptyHost?.isHidden = hasDoc
        markupHost?.isHidden = !hasDoc
        markupSep?.isHidden = !hasDoc
    }
}
