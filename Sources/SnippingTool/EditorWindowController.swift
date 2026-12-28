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
    var contentWidth: Int = 0
    var contentHeight: Int = 0
    var scaleFactor: CGFloat = 1.0
    var autoSavedURL: URL?
    var statusText: String = ""
    var copiedBadgeText: String = ""
    var justCopiedFlash: Bool = false
    var isDirtySinceLastCopy: Bool = false
    var hasUnsyncedAutoSaveEdits: Bool = false
    /// Edits that live only in this window: no auto-saved file to update, and not copied or saved since.
    var hasUnsavedEdits: Bool = false
    /// File the user opened. Never written to except through Save As.
    var originalFile: URL?
    /// Another window or app replaced the saved snip this was editing, so this is now a separate version of it.
    var isSeparateVersion: Bool = false
    var lastWriteChangeCount: Int?
    var canUndo: Bool = false
    var canRedo: Bool = false
    var zoomPercent: Int = 100
    var zoomFactor: Double = 1.0

    var activeTool: EditorTool = .pen
    var lastShapeTool: EditorTool = .arrow
    var strokeColor: SRGBColor = .red
    var highlighterColor: SRGBColor = .yellow
    var strokeWidthPt: Double = 3.5
    var highlighterWidthPt: Double = 18.0
    var textFontSizePt: Double = 18.0
    var shapeFilled: Bool = false
    var shapeFillColor: SRGBColor?
    var textHasBackdrop: Bool = true
    var textBackgroundColor: SRGBColor?
    var backdrop: BackdropStyle = .none
    var cropAspect: CropAspect = .free
    var isCropping: Bool = false
    var selection: Annotation?
    /// Half-typed hex values, keyed by color grid.
    var hexDrafts: [String: String] = [:]
    var hasSelection: Bool = false
    var isBusyOCR: Bool = false
    var sampledColorHex: String?

    // Popover visibility flags (all driven by @Observable — zero @State macros!)
    var showModePopover: Bool = false
    var showDelayPopover: Bool = false
    var showPenPopover: Bool = false
    var showHighlighterPopover: Bool = false
    var showEraserPopover: Bool = false
    var showShapesPopover: Bool = false
    var showTextPopover: Bool = false
    var showEyedropperPopover: Bool = false
    var showZoomPopover: Bool = false
    var showBackdropPopover: Bool = false
    var showResizePopover: Bool = false
    var showSelectionPopover: Bool = false

    var shapeFill: SRGBColor? { shapeFilled ? (shapeFillColor ?? strokeColor) : nil }

    var textBackground: TextBackground {
        guard textHasBackdrop else { return .none }
        return textBackgroundColor.map { .color($0) } ?? .auto
    }

    // Resize popover input fields
    var resizeWidthInput: String = ""
    var resizeHeightInput: String = ""
    var resizeLockAspect: Bool = true
    var resizeError: String?

    // Empty-state miniature thumbnails
    var recentThumbnails: [URL: NSImage] = [:]

    func closeAllPopovers() {
        showModePopover = false
        showDelayPopover = false
        showPenPopover = false
        showHighlighterPopover = false
        showEraserPopover = false
        showShapesPopover = false
        showTextPopover = false
        showEyedropperPopover = false
        showZoomPopover = false
        showBackdropPopover = false
        showResizePopover = false
        showSelectionPopover = false
        hexDrafts = [:]
    }
}

/// Compact drag-out PNG handle embedded in the subtle footer bar.
private final class CompactDragHandleNSView: NSView, NSDraggingSource {
    var imageProvider: (() -> (CGImage, CGFloat, Date)?)?
    private var activePromises: [ObjectIdentifier: PNGFilePromiseDelegate] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5

        let icon = NSImageView(frame: NSRect(x: 4, y: 2, width: 14, height: 14))
        icon.image = NSImage(systemSymbolName: "arrow.up.forward.square", accessibilityDescription: "Drag PNG")
        icon.contentTintColor = .secondaryLabelColor
        addSubview(icon)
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

        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
        let item = NSDraggingItem(pasteboardWriter: provider)
        let aspect = CGFloat(image.width) / max(1, CGFloat(image.height))
        let previewH: CGFloat = 64
        let previewSize = NSSize(width: min(140, max(44, previewH * aspect)), height: previewH)
        let preview = NSImage(cgImage: image, size: previewSize)
        item.setDraggingFrame(NSRect(origin: .zero, size: previewSize), contents: preview)
        let session = beginDraggingSession(with: [item], event: event, source: self)
        activePromises[ObjectIdentifier(session)] = delegate
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let key = ObjectIdentifier(session)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.activePromises.removeValue(forKey: key)
        }
    }
}

private struct CompactDragHandleRepresentable: NSViewRepresentable {
    let imageProvider: () -> (CGImage, CGFloat, Date)?

    func makeNSView(context: Context) -> CompactDragHandleNSView {
        let v = CompactDragHandleNSView(frame: NSRect(x: 0, y: 0, width: 22, height: 18))
        v.imageProvider = imageProvider
        return v
    }

    func updateNSView(_ nsView: CompactDragHandleNSView, context: Context) {
        nsView.imageProvider = imageProvider
    }
}

/// Single-row Windows 11 Snipping Tool command bar with clean icon buttons and flyout popovers.
private struct Win11CommandBarView: View {
    let settings: SettingsStore
    let state: EditorWindowState
    let onNewSnip: () -> Void
    let onSelectTool: (EditorTool) -> Void
    let onToolParamsChanged: () -> Void
    let onEraseAllInk: () -> Void
    let onDeleteSelected: () -> Void
    let onToggleTextActions: () -> Void
    let onScreenColorSampler: () -> Void
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onUpdateSelection: (_ key: String, _ change: @escaping (Annotation) -> Annotation) -> Void
    let onDuplicateSelection: () -> Void
    let onReorderSelection: (_ forward: Bool) -> Void
    let onSelectBackdrop: (BackdropStyle) -> Void
    let onReorient: (ImageTransforms.Orientation) -> Void
    let onCopyPath: () -> Void
    let onRunCommand: () -> Void
    let onPin: () -> Void
    let onCopy: () -> Void
    let onCopy1x: () -> Void
    let onSaveAs: () -> Void
    let onShare: () -> Void
    let onOpenFile: () -> Void
    let onOpenClipboard: () -> Void
    let onAddCapture: (ImageTransforms.CompositeDirection) -> Void
    let onPasteSideBySide: (ImageTransforms.CompositeDirection) -> Void
    let onRepeatLastArea: () -> Void
    let onOpenResizePopover: () -> Void
    let onOpenLibrary: () -> Void
    let onRevealFile: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            // LEFT CLUSTER: Windows 11 [+ New] + Mode dropdown + Delay dropdown
            Button(action: onNewSnip) {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .bold))
                    Text("New")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(height: 30)
                .padding(.horizontal, 12)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New Snip (⌘N / \(settings.hotkey.displayString))")

            // Mode dropdown pill (explicit chevron + pill surface, matching Windows 11)
            Button {
                let next = !state.showModePopover
                state.closeAllPopovers()
                state.showModePopover = next
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: modeSymbol(settings.lastCaptureMode))
                        .font(.system(size: 13))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                .frame(height: 30)
                .padding(.horizontal, 9)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(state.showModePopover ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Capture Mode: \(modeTitle(settings.lastCaptureMode))")
            .help("Capture Mode")
            .popover(isPresented: Binding(get: { state.showModePopover }, set: { state.showModePopover = $0 }), arrowEdge: .bottom) {
                modePopoverContent
            }

            // Delay dropdown pill (always displays active timer badge + chevron)
            Button {
                let next = !state.showDelayPopover
                state.closeAllPopovers()
                state.showDelayPopover = next
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                        .font(.system(size: 12.5))
                    if settings.delaySeconds > 0 {
                        Text("\(settings.delaySeconds)s")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(settings.delaySeconds > 0 ? Color.accentColor : .primary)
                .frame(height: 30)
                .padding(.horizontal, 9)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(state.showDelayPopover || settings.delaySeconds > 0 ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(settings.delaySeconds == 0 ? "Delay Timer: None" : "Delay Timer: \(settings.delaySeconds) seconds")
            .help("Delay Timer")
            .popover(isPresented: Binding(get: { state.showDelayPopover }, set: { state.showDelayPopover = $0 }), arrowEdge: .bottom) {
                delayPopoverContent
            }

            Spacer(minLength: 8)

            // CENTER CLUSTER: Clean Windows 11 ink & markup icons with flyout popovers
            if state.hasDocument {
                HStack(spacing: 2) {
                    // Select (V)
                    toolbarIconButton(
                        symbol: "cursorarrow",
                        active: state.activeTool == .select,
                        accentUnderline: nil,
                        help: "Select / Move / Resize (V)"
                    ) {
                        state.closeAllPopovers()
                        onSelectTool(.select)
                    }

                    // Ballpoint Pen (B / P) + Popover (distinct `pencil` glyph avoids "Font Color A" confusion next to Aa)
                    toolbarIconButton(
                        symbol: "pencil",
                        active: state.activeTool == .pen,
                        accentUnderline: state.strokeColor,
                        help: "Ballpoint Pen (B) — click again for color & size"
                    ) {
                        if state.activeTool == .pen {
                            let next = !state.showPenPopover
                            state.closeAllPopovers()
                            state.showPenPopover = next
                        } else {
                            state.closeAllPopovers()
                            onSelectTool(.pen)
                        }
                    }
                    .popover(isPresented: Binding(get: { state.showPenPopover }, set: { state.showPenPopover = $0 }), arrowEdge: .bottom) {
                        penPopoverContent
                    }

                    // Highlighter (H) + Popover
                    toolbarIconButton(
                        symbol: "highlighter",
                        active: state.activeTool == .highlighter,
                        accentUnderline: state.highlighterColor,
                        help: "Highlighter (H) — click again for color & size"
                    ) {
                        if state.activeTool == .highlighter {
                            let next = !state.showHighlighterPopover
                            state.closeAllPopovers()
                            state.showHighlighterPopover = next
                        } else {
                            state.closeAllPopovers()
                            onSelectTool(.highlighter)
                        }
                    }
                    .popover(isPresented: Binding(get: { state.showHighlighterPopover }, set: { state.showHighlighterPopover = $0 }), arrowEdge: .bottom) {
                        highlighterPopoverContent
                    }

                    // Eraser (E) + Popover
                    toolbarIconButton(
                        symbol: "eraser",
                        active: state.activeTool == .eraser,
                        accentUnderline: nil,
                        help: "Eraser (E) — click again to Erase All Ink"
                    ) {
                        if state.activeTool == .eraser {
                            let next = !state.showEraserPopover
                            state.closeAllPopovers()
                            state.showEraserPopover = next
                        } else {
                            state.closeAllPopovers()
                            onSelectTool(.eraser)
                        }
                    }
                    .popover(isPresented: Binding(get: { state.showEraserPopover }, set: { state.showEraserPopover = $0 }), arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Stroke Eraser")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("Drag across any ink, shape, or text to remove it. Redactions & pixelation stay protected.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Divider()
                            Button(role: .destructive) {
                                state.showEraserPopover = false
                                onEraseAllInk()
                            } label: {
                                Label("Erase all ink", systemImage: "trash")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                        }
                        .padding(12)
                        .frame(width: 210)
                    }

                    // Shapes & Callouts (Arrow, Line, Rect, Oval, Counter, Spotlight, Pixelate, Magnifier, Redact)
                    toolbarIconButton(
                        symbol: shapeClusterSymbol,
                        active: state.activeTool.isShapeOrCallout,
                        accentUnderline: state.activeTool.isShapeOrCallout ? state.strokeColor : nil,
                        help: "Shapes, Counter, Spotlight, Blur & Redact (A/R/O/N/M/K)"
                    ) {
                        let next = !state.showShapesPopover
                        state.closeAllPopovers()
                        if !state.activeTool.isShapeOrCallout {
                            onSelectTool(state.lastShapeTool)
                        }
                        state.showShapesPopover = next
                    }
                    .popover(isPresented: Binding(get: { state.showShapesPopover }, set: { state.showShapesPopover = $0 }), arrowEdge: .bottom) {
                        shapesPopoverContent
                    }

                    // Text (T) + Popover
                    toolbarIconButton(
                        symbol: "textformat",
                        active: state.activeTool == .text,
                        accentUnderline: state.activeTool == .text ? state.strokeColor : nil,
                        help: "Text (T) — click again for size & pill style"
                    ) {
                        if state.activeTool == .text {
                            let next = !state.showTextPopover
                            state.closeAllPopovers()
                            state.showTextPopover = next
                        } else {
                            state.closeAllPopovers()
                            onSelectTool(.text)
                        }
                    }
                    .popover(isPresented: Binding(get: { state.showTextPopover }, set: { state.showTextPopover = $0 }), arrowEdge: .bottom) {
                        textPopoverContent
                    }

                    // Crop & Cut Out (C)
                    toolbarIconButton(
                        symbol: "crop",
                        active: state.activeTool == .crop || state.activeTool == .cutOutHorizontal || state.activeTool == .cutOutVertical,
                        accentUnderline: nil,
                        help: "Crop & Cut Out Strip (C)"
                    ) {
                        state.closeAllPopovers()
                        onSelectTool(state.activeTool == .crop ? .select : .crop)
                    }

                    // Windows 11 Text Actions (OCR + Live Text + Quick Redact)
                    toolbarIconButton(
                        symbol: "text.viewfinder",
                        active: state.activeTool == .liveText,
                        accentUnderline: nil,
                        help: "Text Actions — Select Text, Copy All Text & Quick Redact"
                    ) {
                        state.closeAllPopovers()
                        onToggleTextActions()
                    }
                    .disabled(state.isBusyOCR)

                    // Eyedropper (I)
                    toolbarIconButton(
                        symbol: "eyedropper",
                        active: state.activeTool == .eyedropper,
                        accentUnderline: nil,
                        help: "Color Picker (I) — or hover any pixel and press Tab"
                    ) {
                        if state.activeTool == .eyedropper {
                            let next = !state.showEyedropperPopover
                            state.closeAllPopovers()
                            state.showEyedropperPopover = next
                        } else {
                            state.closeAllPopovers()
                            onSelectTool(.eyedropper)
                        }
                    }
                    .popover(isPresented: Binding(get: { state.showEyedropperPopover }, set: { state.showEyedropperPopover = $0 }), arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Color Picker")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("Click anywhere on the snip (or press Tab while hovering) to copy sRGB HEX.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Pick Anywhere on Screen…") {
                                state.showEyedropperPopover = false
                                onScreenColorSampler()
                            }
                            .controlSize(.small)
                        }
                        .padding(12)
                        .frame(width: 215)
                    }

                    if state.hasSelection {
                        toolbarIconButton(
                            symbol: "slider.horizontal.3",
                            active: state.showSelectionPopover,
                            accentUnderline: state.selection?.color,
                            help: "Style, Duplicate & Reorder Selected"
                        ) {
                            let next = !state.showSelectionPopover
                            state.closeAllPopovers()
                            state.showSelectionPopover = next
                        }
                        .popover(isPresented: Binding(get: { state.showSelectionPopover }, set: { state.showSelectionPopover = $0 }), arrowEdge: .bottom) {
                            SelectionInspectorView(
                                state: state,
                                onUpdate: onUpdateSelection,
                                onDuplicate: onDuplicateSelection,
                                onReorder: onReorderSelection
                            )
                        }
                        toolbarIconButton(symbol: "trash", active: false, accentUnderline: nil, help: "Delete Selected (⌫)") {
                            onDeleteSelected()
                        }
                    }

                    Divider()
                        .frame(height: 18)
                        .padding(.horizontal, 4)

                    // Undo / Redo
                    toolbarIconButton(symbol: "arrow.uturn.backward", active: false, accentUnderline: nil, help: "Undo (⌘Z)") {
                        onUndo()
                    }
                    .disabled(!state.canUndo)
                    .opacity(state.canUndo ? 1 : 0.38)

                    toolbarIconButton(symbol: "arrow.uturn.forward", active: false, accentUnderline: nil, help: "Redo (⇧⌘Z)") {
                        onRedo()
                    }
                    .disabled(!state.canRedo)
                    .opacity(state.canRedo ? 1 : 0.38)
                }
            }

            Spacer(minLength: 8)

            // RIGHT CLUSTER: Clean Windows 11 actions (Zoom moved to clickable footer 100% pill; Copy elevated as primary action)
            HStack(spacing: 3) {
                if state.hasDocument {
                    // Backdrop / Pretty Framing popover
                    toolbarIconButton(
                        symbol: "sparkles.rectangle.stack",
                        active: state.backdrop.isVisible || state.showBackdropPopover,
                        accentUnderline: nil,
                        help: "Backdrop Frame & Shadow"
                    ) {
                        let next = !state.showBackdropPopover
                        state.closeAllPopovers()
                        state.showBackdropPopover = next
                    }
                    .popover(isPresented: Binding(get: { state.showBackdropPopover }, set: { state.showBackdropPopover = $0 }), arrowEdge: .bottom) {
                        backdropPopoverContent
                    }

                    // Pin to Screen (⌘P)
                    toolbarIconButton(symbol: "pin", active: false, accentUnderline: nil, help: "Pin to Screen (⌘P)") {
                        onPin()
                    }

                    // Save As (⌘S)
                    toolbarIconButton(symbol: "square.and.arrow.down", active: false, accentUnderline: nil, help: "Save As… (⌘S)") {
                        onSaveAs()
                    }

                    // Copy (⌘C) — primary export action with subtle pill weight & green checkmark confirmation
                    Button(action: onCopy) {
                        HStack(spacing: 4) {
                            Image(systemName: state.justCopiedFlash ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12, weight: .semibold))
                            Text(state.justCopiedFlash ? "Copied" : "Copy")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(state.justCopiedFlash ? Color.green : Color.primary)
                        .frame(height: 28)
                        .padding(.horizontal, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(state.justCopiedFlash ? Color.green.opacity(0.16) : Color.primary.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(state.justCopiedFlash ? Color.green.opacity(0.35) : Color.primary.opacity(0.10), lineWidth: 0.6)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy PNG")
                    .help("Copy PNG (⌘C) · Option+⌘C for 1× scale")

                    // Share
                    toolbarIconButton(symbol: "square.and.arrow.up", active: false, accentUnderline: nil, help: "Share…") {
                        onShare()
                    }
                }

                // Windows 11 "..." More menu
                Menu {
                    Button("Open File… (⌘O)", action: onOpenFile)
                    Button("Open from Clipboard (⇧⌘V)", action: onOpenClipboard)
                    Button("Repeat Last Area", action: onRepeatLastArea)
                    Button("Library Gallery…", action: onOpenLibrary)

                    if state.hasDocument {
                        Divider()
                        Menu("Add Capture / Side-by-Side") {
                            Button("Capture & Append Right") { onAddCapture(.right) }
                            Button("Capture & Append Below") { onAddCapture(.below) }
                            Divider()
                            Button("Paste Clipboard Image Right") { onPasteSideBySide(.right) }
                            Button("Paste Clipboard Image Below") { onPasteSideBySide(.below) }
                        }
                        Menu("Rotate & Flip") {
                            Button("Rotate Left") { onReorient(.rotateLeft) }
                            Button("Rotate Right") { onReorient(.rotateRight) }
                            Button("Flip Horizontal") { onReorient(.flipHorizontal) }
                            Button("Flip Vertical") { onReorient(.flipVertical) }
                        }
                        Button("Resize Image…", action: onOpenResizePopover)
                        Button("Copy at 1× Scale (⌥⌘C)", action: onCopy1x)
                        if state.autoSavedURL != nil {
                            Button("Copy File Path", action: onCopyPath)
                            Button("Reveal in Finder", action: onRevealFile)
                        }
                        if settings.hasSnipCommand {
                            Button("Run Your Command on This Snip", action: onRunCommand)
                        }
                    }

                    Divider()
                    Button("Settings… (⌘,)", action: onOpenSettings)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13.5, weight: .medium))
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More options")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(.bar)
    }

    // MARK: - Popovers

    private var modePopoverContent: some View {
        let items: [(CaptureMode, String, String)] = [
            (.rectangle, "Rectangle", "rectangle.dashed"),
            (.window, "Window", "macwindow"),
            (.fullScreen, "Full Screen", "rectangle.inset.filled"),
            (.freeform, "Freeform", "lasso"),
            (.scrolling, "Scrolling Capture", "arrow.up.arrow.down"),
            (.ocrQR, "Instant OCR / QR Scan", "text.viewfinder"),
        ]
        return VStack(alignment: .leading, spacing: 2) {
            Text("Capture Mode")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            ForEach(items, id: \.0) { (mode, title, symbol) in
                let selected = settings.lastCaptureMode == mode
                Button {
                    settings.lastCaptureMode = mode
                    state.showModePopover = false
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: symbol)
                            .frame(width: 16)
                        Text(title)
                            .font(.system(size: 12.5))
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(selected ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 210)
    }

    private var delayPopoverContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Delay Timer")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            ForEach(SettingsStore.allowedDelays, id: \.self) { sec in
                let selected = settings.delaySeconds == sec
                Button {
                    settings.delaySeconds = sec
                    state.showDelayPopover = false
                } label: {
                    HStack(spacing: 8) {
                        Text(sec == 0 ? "No delay" : "\(sec) second delay")
                            .font(.system(size: 12.5))
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(selected ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 170)
    }

    private var penPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ballpoint Pen")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ColorSwatchGridView(id: "stroke", state: state, colors: SRGBColor.penPalette, selected: state.strokeColor) { color in
                state.strokeColor = color
                onToolParamsChanged()
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Size")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(state.strokeWidthPt.rounded())) px")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: Binding(
                    get: { state.strokeWidthPt },
                    set: { state.strokeWidthPt = $0; onToolParamsChanged() }
                ), in: 1.5...14.0)
            }
        }
        .padding(14)
        .frame(width: 210)
    }

    private var highlighterPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Highlighter")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ColorSwatchGridView(id: "highlighter", state: state, colors: SRGBColor.highlighterPalette, selected: state.highlighterColor) { color in
                state.highlighterColor = color
                onToolParamsChanged()
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Size")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(state.highlighterWidthPt.rounded())) px")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: Binding(
                    get: { state.highlighterWidthPt },
                    set: { state.highlighterWidthPt = $0; onToolParamsChanged() }
                ), in: 10.0...36.0)
            }
            Text("Snaps straight by default · hold ⌥ for freehand")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 220)
    }

    private var shapesPopoverContent: some View {
        let shapeItems: [(EditorTool, String, String)] = [
            (.arrow, "arrow.up.right", "Arrow (A)"),
            (.line, "line.diagonal", "Line (L)"),
            (.rectangle, "rectangle", "Rect (R)"),
            (.ellipse, "circle", "Oval (O)"),
            (.counter, "1.circle.fill", "Step ① (N)"),
            (.spotlight, "sun.max.fill", "Spotlight (S)"),
            (.magnifier, "plus.magnifyingglass", "Magnifier (Z)"),
            (.pixelate, "checkerboard.rectangle", "Pixelate (M)"),
            (.blur, "drop.halffull", "Blur (U)"),
            (.redact, "rectangle.fill", "Redact (K)"),
            (.redactOutside, "rectangle.inset.filled", "Keep Only (X)"),
        ]
        return VStack(alignment: .leading, spacing: 12) {
            Text("Shapes & Callouts")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(shapeItems, id: \.0) { (tool, sym, label) in
                    let selected = state.activeTool == tool
                    Button {
                        state.lastShapeTool = tool
                        onSelectTool(tool)
                        state.showShapesPopover = false
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: sym)
                                .font(.system(size: 14))
                            Text(label)
                                .font(.system(size: 10))
                                .lineLimit(1)
                        }
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Color.accentColor : Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("Use Redact or Keep Only (blacks out everything else) for secrets. Pixelate and Blur are cosmetic.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            ColorSwatchGridView(id: "stroke", state: state, colors: SRGBColor.penPalette, selected: state.strokeColor) { color in
                state.strokeColor = color
                onToolParamsChanged()
            }

            HStack {
                Text("Size \(Int(state.strokeWidthPt.rounded()))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { state.strokeWidthPt },
                    set: { state.strokeWidthPt = $0; onToolParamsChanged() }
                ), in: 1.5...12.0)
                if state.activeTool == .rectangle || state.activeTool == .ellipse {
                    Toggle("Fill", isOn: Binding(
                        get: { state.shapeFilled },
                        set: { state.shapeFilled = $0; onToolParamsChanged() }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.caption)
                }
            }
            if state.shapeFilled, state.activeTool == .rectangle || state.activeTool == .ellipse {
                ColorSwatchGridView(id: "fill", state: state, colors: SRGBColor.penPalette, selected: state.shapeFill) { color in
                    state.shapeFillColor = color
                    onToolParamsChanged()
                }
            }
        }
        .padding(14)
        .frame(width: 264)
    }

    private var textPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Text")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ColorSwatchGridView(id: "stroke", state: state, colors: SRGBColor.penPalette, selected: state.strokeColor) { color in
                state.strokeColor = color
                onToolParamsChanged()
            }
            Divider()
            HStack {
                Text("Font \(Int(state.textFontSizePt.rounded())) pt")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { state.textFontSizePt },
                    set: { state.textFontSizePt = $0; onToolParamsChanged() }
                ), in: 12.0...42.0)
            }
            Text("Background")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextBackgroundPicker(id: "textBackground", state: state, background: state.textBackground) { background in
                state.textHasBackdrop = background != .none
                if case .color(let color) = background {
                    state.textBackgroundColor = color
                } else {
                    state.textBackgroundColor = nil
                }
                onToolParamsChanged()
            }
        }
        .padding(14)
        .frame(width: 225)
    }

    private var backdropPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pretty Backdrop Frame")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(BackdropPreset.allCases, id: \.self) { preset in
                    let active = (state.backdrop.preset == preset)
                    Button {
                        // Keep the frame settings when switching colors.
                        var style = state.backdrop.isVisible ? state.backdrop : settings.lastBackdrop
                        style.preset = preset
                        onSelectBackdrop(style)
                    } label: {
                        VStack(spacing: 4) {
                            Group {
                                if preset == .none {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.primary.opacity(0.08))
                                        .overlay(Image(systemName: "nosign").font(.caption).foregroundStyle(.secondary))
                                } else {
                                    let (c1, c2) = preset == .custom
                                        ? (settings.lastBackdrop.customStart, settings.lastBackdrop.customEnd)
                                        : preset.gradientColors
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(LinearGradient(
                                            colors: [Color(cgColor: c1.cgColor), Color(cgColor: c2.cgColor)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ))
                                }
                            }
                            .frame(height: 30)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(active ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: active ? 2.5 : 1)
                            )
                            Text(preset.displayName)
                                .font(.system(size: 10))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if state.backdrop.isVisible {
                if state.backdrop.preset == .custom {
                    HStack(spacing: 8) {
                        backdropColorButton("From", \.customStart)
                        backdropColorButton("To", \.customEnd)
                    }
                }
                Divider()
                backdropSlider("Padding", \.padding, 0...2.5)
                backdropSlider("Corners", \.cornerRadiusPt, 0...48)
                backdropSlider("Shadow", \.shadow, 0...2)
            }
        }
        .padding(14)
        .frame(width: 290)
    }

    private func backdropColorButton(_ title: String, _ key: WritableKeyPath<BackdropStyle, SRGBColor>) -> some View {
        Button {
            ColorPanelBridge.shared.present(state.backdrop[keyPath: key]) { color in
                var style = state.backdrop
                style[keyPath: key] = color
                onSelectBackdrop(style)
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(Color(cgColor: state.backdrop[keyPath: key].cgColor))
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.24), lineWidth: 1))
                    .frame(width: 14, height: 14)
                Text(title).font(.caption)
            }
        }
        .controlSize(.small)
    }

    private func backdropSlider(_ title: String, _ key: WritableKeyPath<BackdropStyle, Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .leading)
            Slider(value: Binding(
                get: { state.backdrop[keyPath: key] },
                set: { value in
                    var style = state.backdrop
                    style[keyPath: key] = value
                    onSelectBackdrop(style)
                }
            ), in: range)
        }
    }

    // MARK: - Helpers

    private var shapeClusterSymbol: String {
        switch state.activeTool {
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .counter: return "1.circle.fill"
        case .spotlight: return "sun.max.fill"
        case .pixelate: return "checkerboard.rectangle"
        case .blur: return "drop.halffull"
        case .magnifier: return "plus.magnifyingglass"
        case .redact: return "rectangle.fill"
        case .redactOutside: return "rectangle.inset.filled"
        default: return "square.on.circle"
        }
    }

    private func modeSymbol(_ mode: CaptureMode) -> String {
        switch mode {
        case .rectangle: return "rectangle.dashed"
        case .freeform: return "lasso"
        case .window: return "macwindow"
        case .fullScreen: return "rectangle.inset.filled"
        case .scrolling: return "arrow.up.arrow.down"
        case .ocrQR: return "text.viewfinder"
        }
    }

    private func modeTitle(_ mode: CaptureMode) -> String {
        switch mode {
        case .rectangle: return "Rectangle"
        case .freeform: return "Freeform"
        case .window: return "Window"
        case .fullScreen: return "Full Screen"
        case .scrolling: return "Scrolling Capture"
        case .ocrQR: return "Instant OCR / QR"
        }
    }

    private func toolbarIconButton(
        symbol: String,
        active: Bool,
        accentUnderline: SRGBColor?,
        tintOverride: Color? = nil,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: active ? .semibold : .regular))
                    .foregroundStyle(tintOverride ?? (active ? Color.accentColor : Color.primary))
                if let c = accentUnderline {
                    Capsule()
                        .fill(Color(cgColor: c.cgColor))
                        .frame(width: 14, height: 2.5)
                } else {
                    Color.clear.frame(width: 14, height: 2.5)
                }
            }
            .frame(width: 32, height: 32)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(active ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(help)
        .help(help)
    }
}

/// Contextual floating sub-bar shown ONLY during Windows 11 Text Actions or Crop/Cut-Out modes.
private struct ContextualFloatingPillBar: View {
    let state: EditorWindowState
    let settings: SettingsStore
    let onCopyAllText: () -> Void
    let onQuickRedact: (QuickRedactCategory) -> Void
    let onScanQR: () -> Void
    let onExitTextActions: () -> Void
    let onSelectCropSubTool: (EditorTool) -> Void
    let onSelectCropAspect: (CropAspect) -> Void
    let onApplyCrop: () -> Void
    let onCancelCrop: () -> Void

    var body: some View {
        Group {
            if state.activeTool == .liveText {
                HStack(spacing: 10) {
                    Button(action: onCopyAllText) {
                        Label("Copy all text", systemImage: "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .controlSize(.small)

                    Menu {
                        ForEach(QuickRedactCategory.allCases, id: \.self) { cat in
                            Button(cat.rawValue) { onQuickRedact(cat) }
                        }
                    } label: {
                        Label("Quick redact", systemImage: "eye.slash")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    Button(action: onScanQR) {
                        Label("QR", systemImage: "qrcode.viewfinder")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .controlSize(.small)

                    Toggle("No line breaks", isOn: Binding(
                        get: { settings.ocrRemoveLineBreaks },
                        set: { settings.ocrRemoveLineBreaks = $0 }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                    Divider().frame(height: 16)

                    Button(action: onExitTextActions) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .help("Exit Text Actions (Esc)")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            } else if state.activeTool == .crop || state.activeTool == .cutOutHorizontal || state.activeTool == .cutOutVertical {
                HStack(spacing: 8) {
                    Picker("", selection: Binding(
                        get: { state.activeTool },
                        set: { onSelectCropSubTool($0) }
                    )) {
                        Text("Crop").tag(EditorTool.crop)
                        Text("Cut Out H").tag(EditorTool.cutOutHorizontal)
                        Text("Cut Out V").tag(EditorTool.cutOutVertical)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 230)

                    if state.activeTool == .crop {
                        Picker("Ratio", selection: Binding(get: { state.cropAspect }, set: { onSelectCropAspect($0) })) {
                            ForEach(CropAspect.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                        .help("Crop ratio. Drag past the edge to add empty space.")
                        Button("Apply", action: onApplyCrop)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("Cancel", action: onCancelCrop)
                            .controlSize(.small)
                    } else {
                        Text("Drag a strip across the image to remove it")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Done", action: onCancelCrop)
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            }
        }
    }
}

/// Calm, iconic Windows 11 Snipping Tool empty state with styled keyboard keycaps and visual recents strip.
private struct Win11EmptyStateView: View {
    let settings: SettingsStore
    let autoSaveStore: AutoSaveStore
    let state: EditorWindowState
    let onNewSnip: () -> Void
    let onStartScrolling: () -> Void
    let onStartOCRQR: () -> Void
    let onOpenClipboard: () -> Void
    let onOpenLibrary: () -> Void
    let onOpenRecent: (RecentSnipEntry) -> Void

    private var keycapTokens: [String] {
        var tokens: [String] = []
        let mods = settings.hotkey.carbonModifiers
        if (mods & UInt32(0x1000)) != 0 { tokens.append("⌃") } // controlKey
        if (mods & UInt32(0x0800)) != 0 { tokens.append("⌥") } // optionKey
        if (mods & UInt32(0x0200)) != 0 { tokens.append("⇧") } // shiftKey
        if (mods & UInt32(0x0100)) != 0 { tokens.append("⌘") } // cmdKey
        tokens.append(HotkeyCombo.keyName(for: settings.hotkey.keyCode))
        return tokens
    }

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            VStack(spacing: 14) {
                Image(systemName: "scissors")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(Color.accentColor.opacity(0.88))

                HStack(spacing: 6) {
                    Text("Press")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                    ForEach(Array(keycapTokens.enumerated()), id: \.offset) { idx, key in
                        if idx > 0 {
                            Text("+")
                                .font(.system(size: 13))
                                .foregroundStyle(.tertiary)
                        }
                        Text(key)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                            )
                    }
                    Text("to start a snip")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }

                // Quick secondary utility pills
                HStack(spacing: 8) {
                    quickPill("New Snip", symbol: "plus", primary: true, action: onNewSnip)
                    quickPill("Scrolling", symbol: "arrow.up.arrow.down", primary: false, action: onStartScrolling)
                    quickPill("OCR / QR", symbol: "text.viewfinder", primary: false, action: onStartOCRQR)
                    quickPill("Clipboard", symbol: "doc.on.clipboard", primary: false, action: onOpenClipboard)
                }
                .padding(.top, 4)
            }

            if !autoSaveStore.recents.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Recent Snips")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Library…", action: onOpenLibrary)
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }

                    HStack(spacing: 10) {
                        ForEach(autoSaveStore.recents.prefix(5)) { entry in
                            Button {
                                onOpenRecent(entry)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(Color.primary.opacity(0.05))
                                        if let thumb = state.recentThumbnails[entry.fileURL] {
                                            Image(nsImage: thumb)
                                                .resizable()
                                                .scaledToFit()
                                                .padding(4)
                                        } else {
                                            Image(systemName: "photo")
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .frame(width: 112, height: 74)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                                    )

                                    if entry.pixelWidth > 0 {
                                        Text("\(entry.pixelWidth)×\(entry.pixelHeight)")
                                            .font(.system(size: 9.5).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 620)
                .padding(.top, 12)
            }

            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func quickPill(_ title: String, symbol: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .tint(primary ? .accentColor : nil)
    }
}

/// Minimal Windows 11-style subtle footer bar with clickable Quick Resize, clickable Zoom 100% pill & drag-out grip.
private struct Win11StatusFooterView: View {
    let state: EditorWindowState
    let onApplyResize: (Int, Int) -> Void
    let onZoomTo: (Double) -> Void
    let onZoomFit: () -> Void
    let onRevealFile: () -> Void
    let dragImageProvider: () -> (CGImage, CGFloat, Date)?

    var body: some View {
        HStack(spacing: 12) {
            Button {
                state.resizeWidthInput = "\(state.contentWidth)"
                state.resizeHeightInput = "\(state.contentHeight)"
                state.resizeError = nil
                state.showResizePopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("\(state.pixelWidth) × \(state.pixelHeight) px")
                        .font(.system(size: 11).monospacedDigit())
                    Text("(\(String(format: "%.0f", state.scaleFactor))×)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .help("Click to Resize Image")
            .popover(isPresented: Binding(get: { state.showResizePopover }, set: { state.showResizePopover = $0 }), arrowEdge: .top) {
                resizePopoverContent
            }

            if let url = state.originalFile {
                Text(url.lastPathComponent)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("Your original file. Edits are only saved where you choose with Save As.")
            } else if let url = state.autoSavedURL {
                Button(action: onRevealFile) {
                    Text(url.lastPathComponent)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Reveal auto-saved file in Finder")
            }

            Spacer()

            if !state.statusText.isEmpty {
                Text(state.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if !state.copiedBadgeText.isEmpty {
                Text(state.copiedBadgeText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(state.isDirtySinceLastCopy ? .orange : .secondary)
            }

            Button {
                let next = !state.showZoomPopover
                state.closeAllPopovers()
                state.showZoomPopover = next
            } label: {
                Text("\(state.zoomPercent)%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .help("Click to Adjust Zoom (⌘+ / ⌘- / ⌘0)")
            .popover(isPresented: Binding(get: { state.showZoomPopover }, set: { state.showZoomPopover = $0 }), arrowEdge: .top) {
                zoomPopoverContent
            }

            CompactDragHandleRepresentable(imageProvider: dragImageProvider)
                .frame(width: 22, height: 18)
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(.bar)
    }

    private var zoomPopoverContent: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button { onZoomTo(max(0.1, state.zoomFactor / 1.25)) } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                Slider(value: Binding(
                    get: { max(0.2, min(8.0, state.zoomFactor)) },
                    set: { onZoomTo($0) }
                ), in: 0.2...8.0)
                Button { onZoomTo(min(8.0, state.zoomFactor * 1.25)) } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
            }
            HStack {
                Text("\(state.zoomPercent)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Actual (100%)") { onZoomTo(1.0) }
                    .controlSize(.small)
                Button("Fit") { onZoomFit() }
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 240)
    }

    private var resizePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(!state.backdrop.isVisible ? "Resize Snip" : "Resize Content (px, before backdrop)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Button("50%") {
                    let nw = max(16, state.contentWidth / 2)
                    let nh = max(16, state.contentHeight / 2)
                    state.resizeError = nil
                    state.showResizePopover = false
                    onApplyResize(nw, nh)
                }
                .controlSize(.small)

                if state.scaleFactor > 1.01 {
                    Button("1× Logical") {
                        let nw = max(16, Int((CGFloat(state.contentWidth) / state.scaleFactor).rounded()))
                        let nh = max(16, Int((CGFloat(state.contentHeight) / state.scaleFactor).rounded()))
                        state.resizeError = nil
                        state.showResizePopover = false
                        onApplyResize(nw, nh)
                    }
                    .controlSize(.small)
                }
            }

            Divider()

            HStack(spacing: 6) {
                TextField("W", text: Binding(
                    get: { state.resizeWidthInput },
                    set: { newVal in
                        state.resizeWidthInput = newVal
                        state.resizeError = nil
                        if state.resizeLockAspect,
                           let w = Int(newVal), w > 0, w <= ImageEncoder.maxSafeImageDimension,
                           state.contentWidth > 0
                        {
                            let rawH = (Double(w) * Double(state.contentHeight) / Double(state.contentWidth)).rounded()
                            if rawH.isFinite && rawH >= 1 && rawH <= Double(ImageEncoder.maxSafeImageDimension) {
                                state.resizeHeightInput = "\(Int(rawH))"
                            }
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)

                Text("×").foregroundStyle(.secondary)

                TextField("H", text: Binding(
                    get: { state.resizeHeightInput },
                    set: { newVal in
                        state.resizeHeightInput = newVal
                        state.resizeError = nil
                        if state.resizeLockAspect,
                           let h = Int(newVal), h > 0, h <= ImageEncoder.maxSafeImageDimension,
                           state.contentHeight > 0
                        {
                            let rawW = (Double(h) * Double(state.contentWidth) / Double(state.contentHeight)).rounded()
                            if rawW.isFinite && rawW >= 1 && rawW <= Double(ImageEncoder.maxSafeImageDimension) {
                                state.resizeWidthInput = "\(Int(rawW))"
                            }
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
            }

            if let err = state.resizeError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Toggle("Lock aspect", isOn: Binding(
                    get: { state.resizeLockAspect },
                    set: { state.resizeLockAspect = $0 }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)
                Spacer()
                Button("Apply") {
                    guard let w = Int(state.resizeWidthInput),
                          let h = Int(state.resizeHeightInput),
                          w >= 8, h >= 8
                    else {
                        state.resizeError = "Enter positive integer dimensions (min 8 px)."
                        return
                    }
                    guard ImageEncoder.isSafeBitmapSize(width: w, height: h) else {
                        state.resizeError = "Size too large (max \(ImageEncoder.maxSafeImageDimension) px / 256 MB)."
                        return
                    }
                    state.resizeError = nil
                    state.showResizePopover = false
                    onApplyResize(w, h)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 245)
    }
}

/// Windows 11-faithful merged Editor/Empty-State window controller with single-row command bar,
/// flyout popovers, contextual Text Actions / Crop pills, Pin, Resize, Backdrop, Cut Out & Composite.
final class EditorWindowController: NSObject, NSWindowDelegate {
    let state = EditorWindowState()
    private let settings: SettingsStore
    private let autoSaveStore: AutoSaveStore
    private let clipboardService: ClipboardService
    private let ocrService = TextRecognitionService()
    private var window: NSWindow?
    private var emptyHost: NSHostingView<Win11EmptyStateView>?
    private var contextualHost: NSHostingView<ContextualFloatingPillBar>?
    private var footerHost: NSHostingView<Win11StatusFooterView>?
    private var footerSep: NSBox?
    private var scrollView: EditorCanvasScrollView?
    private var undoObservers: [NSObjectProtocol] = []
    private var ocrRequestCounter: UInt64 = 0
    private var isWindowClosed = false
    /// Document revision a background save is writing right now.
    private var savingRevision: UInt64?
    /// Asks what to do with edits that couldn't be, or haven't been, saved. Replaced in the self-test.
    var askAboutEdits: (_ message: String, _ detail: String) -> NSApplication.ModalResponse = { message, detail in
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: "Save As…")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save").hasDestructiveAction = true
        return alert.runModal()
    }

    var onRequestNewSnip: (() -> Void)?
    var onStartSpecificMode: ((CaptureMode) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenFile: (() -> Void)?
    var onOpenClipboard: (() -> Void)?
    var onRepeatLastArea: (() -> Void)?
    var onOpenLibrary: (() -> Void)?
    var onOpenRecent: ((RecentSnipEntry) -> Void)?
    var onCopyPath: ((URL) -> Void)?
    var onRunCommand: ((SnipDocument, CGImage) -> Void)?
    var onPinImage: ((CGImage, CGFloat, Date) -> Void)?
    var onAddCapture: ((EditorWindowController, ImageTransforms.CompositeDirection) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    var onClosed: ((EditorWindowController) -> Void)?

    var isVisible: Bool { window?.isVisible == true }
    var nsWindow: NSWindow? { window }
    var scrollCanvas: EditorCanvasDocumentView? { scrollView?.canvasView }

    init(settings: SettingsStore, autoSaveStore: AutoSaveStore, clipboardService: ClipboardService) {
        self.settings = settings
        self.autoSaveStore = autoSaveStore
        self.clipboardService = clipboardService
        super.init()
        restorePersistedToolSettings()
    }

    isolated deinit {
        for obs in undoObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func restorePersistedToolSettings() {
        let persistedTool = EditorTool(rawValue: settings.lastEditorToolRaw) ?? .pen
        switch persistedTool {
        case .crop, .cutOutHorizontal, .cutOutVertical, .liveText:
            state.activeTool = .pen
        default:
            state.activeTool = persistedTool
        }
        if state.activeTool.isShapeOrCallout {
            state.lastShapeTool = state.activeTool
        }
        state.strokeColor = settings.lastStrokeColor
        state.highlighterColor = settings.lastHighlighterColor
        state.strokeWidthPt = settings.lastStrokeWidthPt
        state.highlighterWidthPt = settings.lastHighlighterWidthPt
        state.textFontSizePt = settings.lastTextFontSizePt
        state.shapeFilled = settings.lastShapeFilled
        state.shapeFillColor = settings.lastShapeFillColor
        state.textHasBackdrop = settings.lastTextHasBackdrop
        state.textBackgroundColor = settings.lastTextBackgroundColor
    }

    func prepareWindowForTabbing() -> NSWindow {
        ensureWindow()
        return window!
    }

    func showEmptyOrCurrent() {
        ensureWindow()
        isWindowClosed = false
        loadRecentThumbnails()
        updateContentVisibility()
        showAndActivate()
    }

    func openDocument(_ document: SnipDocument, autoSavedURL: URL?, originalFile: URL? = nil, copiedChangeCount: Int?) {
        ensureWindow()
        isWindowClosed = false
        ocrRequestCounter &+= 1
        window?.undoManager?.removeAllActions()
        state.closeAllPopovers()
        state.autoSavedURL = autoSavedURL
        state.lastWriteChangeCount = copiedChangeCount
        state.isDirtySinceLastCopy = false
        state.hasUnsyncedAutoSaveEdits = false
        state.originalFile = originalFile
        state.isSeparateVersion = false
        savingRevision = nil
        setHasUnsavedEdits(false)
        state.copiedBadgeText = copiedChangeCount != nil ? "Copied ✓" : ""
        state.statusText = ""
        state.sampledColorHex = nil
        state.backdrop = document.backdrop
        state.isCropping = false
        state.cropAspect = .free
        state.hasSelection = false
        state.selection = nil
        scrollView?.canvasView.cropAspectRatio = nil

        restorePersistedToolSettings()
        scrollView?.canvasView.activeTool = state.activeTool
        applyToolSettingsToCanvas()
        scrollView?.canvasView.loadDocument(document)
        syncStateFromCanvas(isUserEdit: false)
        updateContentVisibility()
        window?.title = originalFile?.lastPathComponent ?? autoSavedURL?.deletingPathExtension().lastPathComponent ?? "Snipping Tool"
        showAndActivate()

        if let canvas = scrollView?.canvasView {
            window?.makeFirstResponder(canvas)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollView?.zoomToFit()
            if let canvas = self.scrollView?.canvasView {
                self.window?.makeFirstResponder(canvas)
            }
        }
    }

    // MARK: - Core Actions

    func copyCurrent(downscaleTo1x: Bool) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let rendered = currentFlattenedImage(), let doc = scrollView?.canvasView.document else { return }
        let receipt = clipboardService.copyImage(
            rendered,
            scaleFactor: doc.scaleFactor,
            downscaleTo1x: downscaleTo1x
        )
        syncAutoSavedFileIfNeeded(preRendered: rendered)
        guard receipt.writeSucceeded else {
            state.statusText = "Failed to write image to clipboard"
            return
        }
        state.lastWriteChangeCount = receipt.changeCount
        state.isDirtySinceLastCopy = false
        setHasUnsavedEdits(false)
        state.copiedBadgeText = downscaleTo1x ? "Copied (1×) ✓" : "Copied ✓"
        state.justCopiedFlash = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            self?.state.justCopiedFlash = false
        }
    }

    @discardableResult
    func saveCurrentAs() -> Bool {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let rendered = currentFlattenedImage(), let doc = scrollView?.canvasView.document else { return false }
        syncAutoSavedFileIfNeeded(preRendered: rendered)
        guard let saved = autoSaveStore.presentSaveAsPanel(
            for: rendered,
            scaleFactor: doc.scaleFactor,
            suggestedDate: doc.createdAt,
            originalFile: state.isSeparateVersion
                ? state.originalFile.map {
                    // Don't suggest replacing the newer version.
                    $0.deletingLastPathComponent().appendingPathComponent($0.deletingPathExtension().lastPathComponent + " copy.png")
                }
                : state.originalFile,
            ownSnip: state.autoSavedURL.map { ($0, doc) },
            attachedTo: window
        ) else { return false }
        if let own = state.autoSavedURL, SavedSnipFiles.isSame(own, saved) { state.hasUnsyncedAutoSaveEdits = false }
        if let original = state.originalFile, SavedSnipFiles.isSame(original, saved) { state.isSeparateVersion = false }
        setHasUnsavedEdits(false)
        state.statusText = "Saved \(saved.lastPathComponent)"
        return true
    }

    // MARK: - Unsaved Edits

    private func setHasUnsavedEdits(_ unsaved: Bool) {
        state.hasUnsavedEdits = unsaved
        window?.isDocumentEdited = unsaved
    }

    func isEditing(savedSnip url: URL) -> Bool {
        guard !isWindowClosed, state.hasDocument, let own = state.autoSavedURL else { return false }
        return SavedSnipFiles.isSame(own, url)
    }

    /// Stops writing to the saved snip, which now holds someone else's version. What is in this window becomes a
    /// separate picture that closing asks about.
    func detachFromSavedSnip() {
        guard let url = state.autoSavedURL else { return }
        let hasEdits = state.hasUnsyncedAutoSaveEdits || window?.undoManager?.canUndo == true
        state.autoSavedURL = nil
        state.hasUnsyncedAutoSaveEdits = false
        state.originalFile = url
        state.isSeparateVersion = true
        state.statusText = "The saved file was changed elsewhere, so this window no longer updates it"
        setHasUnsavedEdits(hasEdits)
    }

    /// Finishes saving to the auto-saved file before returning. Edits stay marked as unsaved if that fails.
    private func saveToSavedSnipNow() -> (any Error)? {
        guard state.hasUnsyncedAutoSaveEdits, let url = state.autoSavedURL, let doc = scrollView?.canvasView.document else { return nil }
        do {
            guard let rendered = currentFlattenedImage() else { throw SavedSnipError.encodingFailed }
            try autoSaveStore.overwriteAutoSavedFileNow(at: url, with: rendered, document: doc)
            state.hasUnsyncedAutoSaveEdits = false
            setHasUnsavedEdits(false)
            return nil
        } catch {
            reportFailedSave(error, url: url)
            return error
        }
    }

    private func reportFailedSave(_ error: any Error, url: URL) {
        fputs("[SnippingTool] Couldn't update \(url.lastPathComponent): \(error.localizedDescription)\n", stderr)
        if case SavedSnipError.changedElsewhere = error {
            detachFromSavedSnip()
        } else {
            window?.isDocumentEdited = true
            state.statusText = "Couldn’t save to \(url.lastPathComponent)"
        }
    }

    /// Saves what it can and asks about edits that exist only in this window. Returns false if the user cancels.
    func confirmDiscardingUnsavedEdits() -> Bool {
        guard !isWindowClosed else { return true }
        scrollView?.canvasView.commitActiveTextIfNeeded()
        // While the clipboard still holds this snip, the edited version goes back onto it and nothing is lost.
        autoRecopyIfStillOwner()
        let savedSnip = state.autoSavedURL
        let failure = saveToSavedSnipNow()
        guard failure != nil || state.hasUnsavedEdits, let window else { return true }

        let message: String
        let detail: String
        if let failure, let savedSnip {
            message = "Your edits to “\(savedSnip.lastPathComponent)” couldn’t be saved"
            // macOS's full description names our temporary file; its reason alone is the useful part.
            let reason = (failure as NSError).localizedFailureReason ?? failure.localizedDescription
            detail = state.isSeparateVersion
                ? "\(reason) You can save this version as a separate file."
                : "\(reason) The saved file still shows the version before them, including anything you redacted since."
        } else {
            message = "Save your edits to “\(state.originalFile?.lastPathComponent ?? "this image")”?"
            detail = "They aren’t saved or copied anywhere yet."
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        switch askAboutEdits(message, detail) {
        case .alertFirstButtonReturn:
            guard saveCurrentAs() else { return false }
        case .alertThirdButtonReturn:
            break
        default:
            return false
        }
        state.hasUnsyncedAutoSaveEdits = false
        setHasUnsavedEdits(false)
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmDiscardingUnsavedEdits()
    }

    /// Writes any pending edits back to the auto-saved file.
    func flushPendingEdits() {
        guard !isWindowClosed else { return }
        scrollView?.canvasView.commitActiveTextIfNeeded()
        _ = saveToSavedSnipNow()
    }

    // MARK: - Pasted & Dropped Images, Selection

    /// ⌘V reaches the window's delegate when no text field wants it.
    @objc func paste(_ sender: Any?) {
        guard state.hasDocument else {
            onOpenClipboard?()
            return
        }
        guard let (image, scale) = Self.readImageFromGeneralPasteboard() else {
            state.statusText = "No image on the clipboard"
            return
        }
        scrollView?.canvasView.addImageLayer(image, imageScale: scale)
        state.statusText = "Image added. Drag it past the edge to widen the canvas."
    }

    private func handleDrop(_ images: [(image: CGImage, scale: CGFloat, file: URL?)], at windowPoint: NSPoint) {
        guard state.hasDocument, let canvas = scrollView?.canvasView else {
            guard let first = images.first else { return }
            let doc = SnipDocument(baseImage: first.image, scaleFactor: first.scale, captureMode: .rectangle)
            openDocument(doc, autoSavedURL: nil, originalFile: first.file, copiedChangeCount: nil)
            if images.count > 1 { handleDrop(Array(images.dropFirst()), at: windowPoint) }
            return
        }
        for item in images {
            canvas.addImageLayer(item.image, imageScale: item.scale, centeredAt: canvas.convert(windowPoint, from: nil))
        }
    }

    func duplicateSelection() { scrollView?.canvasView.duplicateSelection() }

    func reorderSelection(forward: Bool) { scrollView?.canvasView.reorderSelection(forward: forward) }

    func reorient(_ orientation: ImageTransforms.Orientation) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let canvas = scrollView?.canvasView, let doc = canvas.document,
              let content = DocumentRenderer.renderContent(doc),
              let turned = ImageTransforms.reorient(content, orientation)
        else { return }
        let turns = orientation == .rotateLeft || orientation == .rotateRight
        canvas.replaceWholeDocument(with: turned, actionName: turns ? "Rotate" : "Flip")
    }

    func pinCurrent() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let rendered = currentFlattenedImage(), let doc = scrollView?.canvasView.document else { return }
        onPinImage?(rendered, doc.scaleFactor, doc.createdAt)
    }

    func applyResize(width: Int, height: Int) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard ImageEncoder.isSafeBitmapSize(width: width, height: height) else {
            state.statusText = "Resize rejected: exceeds maximum safe image size"
            return
        }
        guard let doc = scrollView?.canvasView.document,
              let content = DocumentRenderer.renderContent(doc),
              let resized = ImageEncoder.resize(content, width: width, height: height)
        else {
            state.statusText = "Resize failed"
            return
        }
        let newScale: CGFloat = (width <= Int((CGFloat(content.width) / max(1, doc.scaleFactor)).rounded())) ? 1.0 : doc.scaleFactor
        scrollView?.canvasView.replaceWholeDocument(with: resized, newScaleFactor: newScale, actionName: "Resize Image")
        state.statusText = "Resized to \(width) × \(height) px"
        DispatchQueue.main.async { [weak self] in self?.scrollView?.zoomToFit() }
    }

    func appendCompositeImage(
        _ addition: CGImage,
        additionScale: CGFloat = 1.0,
        direction: ImageTransforms.CompositeDirection
    ) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let doc = scrollView?.canvasView.document,
              let primary = DocumentRenderer.renderContent(doc)
        else { return }
        let isDark = window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let gapBg = isDark ? SRGBColor(r: 0.12, g: 0.12, b: 0.14, a: 1.0) : SRGBColor(r: 0.92, g: 0.93, b: 0.95, a: 1.0)
        guard let combined = ImageTransforms.composite(
            primary: primary,
            addition: addition,
            direction: direction,
            gapPx: Int(12 * doc.scaleFactor),
            backgroundColor: gapBg,
            primaryScale: doc.scaleFactor,
            additionScale: additionScale
        ) else { return }
        scrollView?.canvasView.replaceWholeDocument(with: combined, actionName: "Add Capture")
        state.statusText = "Combined into \(combined.width) × \(combined.height) px"
        DispatchQueue.main.async { [weak self] in self?.scrollView?.zoomToFit() }
    }

    func pasteClipboardSideBySide(direction: ImageTransforms.CompositeDirection) {
        guard let (img, scale) = Self.readImageFromGeneralPasteboard() else {
            state.statusText = "No image on clipboard"
            return
        }
        appendCompositeImage(img, additionScale: scale, direction: direction)
    }

    /// Reads an sRGB image and its logical DPI scale factor from the general pasteboard,
    /// opening real image files copied in Finder instead of Finder's file icon.
    static func readImageFromGeneralPasteboard() -> (image: CGImage, scaleFactor: CGFloat)? {
        readImages(from: .general).first.map { ($0.image, $0.scale) }
    }

    static func readImages(from pb: NSPasteboard) -> [(image: CGImage, scale: CGFloat, file: URL?)] {
        func decodeWithScale(_ data: Data) -> (CGImage, CGFloat)? {
            guard let raw = ImageEncoder.decodeImage(data),
                  let srgb = ImageEncoder.convertToSRGB(raw)
            else { return nil }
            var scale: CGFloat = 1.0
            if let dpi = ImageEncoder.readImageDPI(data), dpi.dpiWidth > 100 {
                scale = max(1.0, CGFloat((dpi.dpiWidth / 72.0).rounded()))
            }
            return (srgb, scale)
        }

        // Files first: for an image copied in Finder the other types only hold its icon.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls.compactMap { url in
                guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
                      type.conforms(to: .image),
                      let data = try? Data(contentsOf: url),
                      let (image, scale) = decodeWithScale(data)
                else { return nil }
                return (image, scale, url)
            }
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pb.data(forType: type), let (image, scale) = decodeWithScale(data) {
                return [(image, scale, nil)]
            }
        }
        if let nsImg = NSImage(pasteboard: pb), let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let srgb = ImageEncoder.convertToSRGB(cg)
        {
            let scale = nsImg.size.width > 0 ? max(1.0, (CGFloat(cg.width) / nsImg.size.width).rounded()) : 1.0
            return [(srgb, scale, nil)]
        }
        return []
    }

    func performUndo() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        window?.undoManager?.undo()
        syncUndoButtonStates()
    }

    func performRedo() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        window?.undoManager?.redo()
        syncUndoButtonStates()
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

    // MARK: - Windows 11 Text Actions (OCR, Live Text, Quick Redact, QR)

    private func nextOCRRequest() -> (id: UInt64, revision: UInt64) {
        ocrRequestCounter &+= 1
        let rev = scrollView?.canvasView.documentRevision ?? 0
        return (ocrRequestCounter, rev)
    }

    private func isOCRRequestStillValid(id: UInt64, revision: UInt64) -> Bool {
        guard !isWindowClosed,
              id == ocrRequestCounter,
              let canvas = scrollView?.canvasView,
              canvas.documentRevision == revision
        else {
            return false
        }
        return true
    }

    func copyAllText() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage() else { return }
        let req = nextOCRRequest()
        let pbCountAtStart = NSPasteboard.general.changeCount
        state.isBusyOCR = true
        state.statusText = "Recognizing text…"
        let removeBreaks = settings.ocrRemoveLineBreaks
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.ocrRequestCounter == req.id { self.state.isBusyOCR = false }
            }
            do {
                let text = try await self.ocrService.extractTranscript(from: flattened, removeLineBreaks: removeBreaks)
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
                // Avoid silently clobbering something the user copied externally while OCR was in flight.
                if NSPasteboard.general.changeCount != pbCountAtStart {
                    self.state.statusText = "Clipboard changed during scan — click Copy all text again"
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self.state.statusText = "Copied \(text.count) characters of text"
            } catch {
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
                self.state.statusText = error.localizedDescription
            }
        }
    }

    func scanQRCode() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage() else { return }
        let req = nextOCRRequest()
        let pbCountAtStart = NSPasteboard.general.changeCount
        state.isBusyOCR = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.ocrRequestCounter == req.id { self.state.isBusyOCR = false }
            }
            if let qr = await self.ocrService.detectQRCode(in: flattened) {
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
                if NSPasteboard.general.changeCount != pbCountAtStart {
                    self.state.statusText = "Clipboard changed during scan — try QR again"
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(qr, forType: .string)
                self.state.statusText = "Copied QR: \(qr)"
            } else {
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
                self.state.statusText = "No QR code detected"
            }
        }
    }

    func toggleTextActionsMode() {
        guard let canvas = scrollView?.canvasView else { return }
        if state.activeTool == .liveText {
            ocrRequestCounter &+= 1
            selectTool(.select)
            state.statusText = ""
            return
        }
        canvas.commitActiveTextIfNeeded()
        runLiveTextAnalysis(enterMode: true)
    }

    private func runLiveTextAnalysis(enterMode: Bool) {
        guard let flattened = currentFlattenedImage() else { return }
        let req = nextOCRRequest()
        state.isBusyOCR = true
        state.statusText = "Scanning text…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.ocrRequestCounter == req.id { self.state.isBusyOCR = false }
            }
            do {
                let analysis = try await self.ocrService.analyzeForLiveText(flattened)
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
                if enterMode {
                    self.selectTool(.liveText)
                }
                guard self.state.activeTool == .liveText else { return }
                self.scrollView?.canvasView.setLiveTextAnalysis(analysis)
                self.state.statusText = "Text Actions active — select text or click Copy all text / Quick redact"
            } catch {
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
                if enterMode {
                    self.selectTool(.liveText)
                }
                self.state.statusText = error.localizedDescription
            }
        }
    }

    func runQuickRedact(category: QuickRedactCategory) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let doc = scrollView?.canvasView.document,
              let flattenedContent = DocumentRenderer.renderContent(doc)
        else { return }
        let req = nextOCRRequest()
        let cropOrigin = doc.cropRect?.rect.origin ?? .zero
        state.isBusyOCR = true
        state.statusText = "Scanning for sensitive info…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.ocrRequestCounter == req.id { self.state.isBusyOCR = false }
            }
            do {
                let rects = try await self.ocrService.detectQuickRedactRects(
                    in: flattenedContent,
                    category: category,
                    cropOrigin: cropOrigin
                )
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
                if rects.isEmpty {
                    self.state.statusText = "No matching items detected"
                } else {
                    let redactions = rects.map { Annotation.redact(id: UUID(), rect: $0, color: .black) }
                    self.scrollView?.canvasView.appendExternalAnnotations(redactions, actionName: "Quick Redact")
                    // Immediately scrub any auto-saved copy on disk so redacted secrets never linger.
                    self.syncAutoSavedFileIfNeeded()
                    self.state.statusText = "Redacted \(redactions.count) item(s) — ⌘Z to undo"
                    // If Live Text mode is active, refresh the overlay against the post-redaction image.
                    if self.state.activeTool == .liveText {
                        self.runLiveTextAnalysis(enterMode: false)
                    }
                }
            } catch {
                guard self.isOCRRequestStillValid(id: req.id, revision: req.revision) else { return }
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
        let anchor = NSRect(x: contentView.bounds.maxX - 70, y: contentView.bounds.maxY - 40, width: 20, height: 20)
        picker.show(relativeTo: anchor, of: contentView, preferredEdge: .minY)
    }

    // MARK: - Window Delegate, Auto-Save Sync & Conditional Auto-Copy

    func windowDidResignKey(_ notification: Notification) {
        autoRecopyIfStillOwner()
        syncAutoSavedFileIfNeeded()
    }

    func windowWillClose(_ notification: Notification) {
        isWindowClosed = true
        ocrRequestCounter &+= 1
        scrollView?.canvasView.commitActiveTextIfNeeded()
        autoRecopyIfStillOwner()
        _ = saveToSavedSnipNow()
        onVisibilityChanged?(false)
        onClosed?(self)
    }

    /// Saves to the auto-saved file in the background. The edits only stop counting as unsaved once they are on disk.
    private func syncAutoSavedFileIfNeeded(preRendered: CGImage? = nil) {
        guard state.hasUnsyncedAutoSaveEdits,
              let url = state.autoSavedURL,
              let canvas = scrollView?.canvasView,
              let doc = canvas.document,
              savingRevision != canvas.documentRevision,
              let rendered = preRendered ?? currentFlattenedImage()
        else {
            return
        }
        let revision = canvas.documentRevision
        savingRevision = revision
        autoSaveStore.overwriteAutoSavedFile(at: url, with: rendered, document: doc) { [weak self] result in
            guard let self, self.state.autoSavedURL == url else { return }
            if self.savingRevision == revision { self.savingRevision = nil }
            guard self.scrollView?.canvasView.documentRevision == revision else { return }
            switch result {
            case .success:
                self.state.hasUnsyncedAutoSaveEdits = false
                self.window?.isDocumentEdited = false
            case .failure(let error):
                if self.state.hasUnsyncedAutoSaveEdits { self.reportFailedSave(error, url: url) }
            }
        }
    }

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
        guard receipt.writeSucceeded else { return }
        state.lastWriteChangeCount = receipt.changeCount
        state.isDirtySinceLastCopy = false
        setHasUnsavedEdits(false)
        state.copiedBadgeText = settings.copyAt1x ? "Copied (1×) ✓" : "Copied ✓"
    }

    // MARK: - Tool Wiring & Layout

    private func selectTool(_ tool: EditorTool) {
        state.activeTool = tool
        if tool.isShapeOrCallout {
            state.lastShapeTool = tool
        }
        switch tool {
        case .crop, .cutOutHorizontal, .cutOutVertical, .liveText:
            break
        default:
            settings.lastEditorToolRaw = tool.rawValue
        }
        scrollView?.canvasView.activeTool = tool
        applyToolSettingsToCanvas()
        updateContextualPillVisibility()
    }

    private func applyToolSettingsToCanvas() {
        settings.lastStrokeColor = state.strokeColor
        settings.lastHighlighterColor = state.highlighterColor
        settings.lastStrokeWidthPt = state.strokeWidthPt
        settings.lastHighlighterWidthPt = state.highlighterWidthPt
        settings.lastTextFontSizePt = state.textFontSizePt
        settings.lastShapeFilled = state.shapeFilled
        settings.lastShapeFillColor = state.shapeFillColor
        settings.lastTextHasBackdrop = state.textHasBackdrop
        settings.lastTextBackgroundColor = state.textBackgroundColor

        guard let canvas = scrollView?.canvasView else { return }
        canvas.strokeColor = state.strokeColor
        canvas.highlighterColor = state.highlighterColor
        canvas.strokeWidthPt = CGFloat(state.strokeWidthPt)
        canvas.highlighterWidthPt = CGFloat(state.highlighterWidthPt)
        canvas.textFontSizePt = CGFloat(state.textFontSizePt)
        canvas.shapeFill = state.shapeFill
        canvas.textBackground = state.textBackground
    }

    private func currentFlattenedImage() -> CGImage? {
        scrollView?.canvasView.renderExportImage()
    }

    private func syncUndoButtonStates() {
        state.canUndo = window?.undoManager?.canUndo ?? false
        state.canRedo = window?.undoManager?.canRedo ?? false
    }

    private func syncStateFromCanvas(isUserEdit: Bool) {
        guard let canvas = scrollView?.canvasView, let doc = canvas.document else {
            state.hasDocument = false
            return
        }
        state.hasDocument = true
        let totalSize = doc.pixelSize
        let contentSize = doc.contentPixelSize
        state.pixelWidth = Int(totalSize.width)
        state.pixelHeight = Int(totalSize.height)
        state.contentWidth = Int(contentSize.width)
        state.contentHeight = Int(contentSize.height)
        state.scaleFactor = doc.scaleFactor
        state.backdrop = doc.backdrop
        syncUndoButtonStates()
        if isUserEdit {
            state.isDirtySinceLastCopy = true
            if state.autoSavedURL != nil {
                state.hasUnsyncedAutoSaveEdits = true
            } else {
                setHasUnsavedEdits(true)
            }
            state.copiedBadgeText = "Edited · ⌘C"
        }
    }

    /// A file this window may be showing, as a thumbnail or as the picture it was opened from, holds something new.
    func fileWasOverwritten(_ url: URL) {
        if let original = state.originalFile, SavedSnipFiles.isSame(original, url) { state.isSeparateVersion = true }
        for cached in Array(state.recentThumbnails.keys) where SavedSnipFiles.isSame(cached, url) {
            state.recentThumbnails.removeValue(forKey: cached)
        }
        if !state.hasDocument, isVisible { loadRecentThumbnails() }
    }

    private func loadRecentThumbnails() {
        let topEntries = Array(autoSaveStore.recents.prefix(5))
        let activeURLs = Set(topEntries.map(\.fileURL))
        for cachedURL in Array(state.recentThumbnails.keys) where !activeURLs.contains(cachedURL) {
            state.recentThumbnails.removeValue(forKey: cachedURL)
        }
        for entry in topEntries where state.recentThumbnails[entry.fileURL] == nil {
            let url = entry.fileURL
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 260,
                ]
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                else { return }
                Task { @MainActor [weak self] in
                    self?.state.recentThumbnails[url] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }
        }
    }

    private func showAndActivate() {
        guard let window else { return }
        // Order window front BEFORE notifying visibility so `window.isVisible` is true and
        // AppDelegate immediately promotes the app from `.accessory` to `.regular` (Dock/Cmd-Tab/menu bar).
        window.makeKeyAndOrderFront(nil)
        onVisibilityChanged?(true)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let window else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            if let canvas = self?.scrollView?.canvasView, self?.state.hasDocument == true {
                window.makeFirstResponder(canvas)
            }
        }
    }

    private func ensureWindow() {
        guard window == nil else { return }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 720, height: 440)
        win.title = "Snipping Tool"
        win.titlebarAppearsTransparent = false
        win.tabbingMode = .preferred
        win.isReleasedWhenClosed = false
        win.delegate = self

        let root = NSView(frame: win.contentLayoutRect)
        root.autoresizingMask = [.width, .height]

        let topBar = NSHostingView(
            rootView: Win11CommandBarView(
                settings: settings,
                state: state,
                onNewSnip: { [weak self] in self?.onRequestNewSnip?() },
                onSelectTool: { [weak self] tool in self?.selectTool(tool) },
                onToolParamsChanged: { [weak self] in self?.applyToolSettingsToCanvas() },
                onEraseAllInk: { [weak self] in self?.scrollView?.canvasView.eraseAllInkAndShapes() },
                onDeleteSelected: { [weak self] in self?.scrollView?.canvasView.deleteSelectedAnnotation() },
                onToggleTextActions: { [weak self] in self?.toggleTextActionsMode() },
                onScreenColorSampler: { [weak self] in self?.launchScreenColorSampler() },
                onUndo: { [weak self] in self?.performUndo() },
                onRedo: { [weak self] in self?.performRedo() },
                onUpdateSelection: { [weak self] key, change in self?.scrollView?.canvasView.updateSelection(key: key, change) },
                onDuplicateSelection: { [weak self] in self?.duplicateSelection() },
                onReorderSelection: { [weak self] forward in self?.reorderSelection(forward: forward) },
                onSelectBackdrop: { [weak self] style in
                    if style.isVisible { self?.settings.lastBackdrop = style }
                    self?.state.backdrop = style
                    self?.scrollView?.canvasView.setBackdrop(style)
                },
                onReorient: { [weak self] orientation in self?.reorient(orientation) },
                onCopyPath: { [weak self] in
                    guard let self, let url = self.state.autoSavedURL else { return }
                    self.syncAutoSavedFileIfNeeded()
                    self.onCopyPath?(url)
                    self.state.statusText = "File path copied"
                },
                onRunCommand: { [weak self] in
                    self?.scrollView?.canvasView.commitActiveTextIfNeeded()
                    guard let self, let doc = self.scrollView?.canvasView.document, let image = self.currentFlattenedImage() else { return }
                    self.onRunCommand?(doc, image)
                    self.state.statusText = "Running your command…"
                },
                onPin: { [weak self] in self?.pinCurrent() },
                onCopy: { [weak self] in self?.copyCurrent(downscaleTo1x: self?.settings.copyAt1x ?? false) },
                onCopy1x: { [weak self] in self?.copyCurrent(downscaleTo1x: true) },
                onSaveAs: { [weak self] in self?.saveCurrentAs() },
                onShare: { [weak self] in self?.presentShareSheet() },
                onOpenFile: { [weak self] in self?.onOpenFile?() },
                onOpenClipboard: { [weak self] in self?.onOpenClipboard?() },
                onAddCapture: { [weak self] dir in
                    guard let self else { return }
                    self.onAddCapture?(self, dir)
                },
                onPasteSideBySide: { [weak self] dir in self?.pasteClipboardSideBySide(direction: dir) },
                onRepeatLastArea: { [weak self] in self?.onRepeatLastArea?() },
                onOpenResizePopover: { [weak self] in
                    guard let self else { return }
                    self.state.resizeWidthInput = "\(self.state.contentWidth)"
                    self.state.resizeHeightInput = "\(self.state.contentHeight)"
                    self.state.resizeError = nil
                    self.state.showResizePopover = true
                },
                onOpenLibrary: { [weak self] in self?.onOpenLibrary?() },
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

        let centerContainer = ImageDropView()
        centerContainer.onDrop = { [weak self] images, point in self?.handleDrop(images, at: point) }
        centerContainer.translatesAutoresizingMaskIntoConstraints = false

        let sv = EditorCanvasScrollView(frame: .zero)
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.onZoomChanged = { [weak self] mag in
            self?.state.zoomFactor = Double(mag)
            self?.state.zoomPercent = Int((mag * 100.0).rounded())
        }
        sv.canvasView.onDocumentChanged = { [weak self] isUserEdit in
            self?.syncStateFromCanvas(isUserEdit: isUserEdit)
        }
        sv.canvasView.onSelectionChanged = { [weak self] selID in
            self?.state.hasSelection = (selID != nil)
            self?.state.selection = self?.scrollView?.canvasView.selectedAnnotation
            if selID == nil { self?.state.showSelectionPopover = false }
        }
        sv.canvasView.onCanvasResized = { [weak self] in
            guard let sv = self?.scrollView, sv.isFitted else { return }
            sv.zoomToFit()
        }
        sv.canvasView.onCropStateChanged = { [weak self] cropping in
            self?.state.isCropping = cropping
            self?.updateContextualPillVisibility()
        }
        sv.canvasView.onEyedropperSampled = { [weak self] _, hex in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hex, forType: .string)
            self?.state.sampledColorHex = hex
            self?.state.statusText = "Copied color \(hex)"
        }
        sv.canvasView.onShortcutToolSelected = { [weak self] tool in
            self?.selectTool(tool)
        }
        sv.canvasView.onEscapeEmptyPressed = { [weak self] in
            guard let self, self.settings.escCopiesAndClosesEditor else { return }
            self.copyCurrent(downscaleTo1x: self.settings.copyAt1x)
            self.window?.performClose(nil)
        }
        centerContainer.addSubview(sv)
        self.scrollView = sv

        // Floating contextual sub-bar (Windows 11 Text Actions / Crop / Cut Out)
        let contextual = NSHostingView(
            rootView: ContextualFloatingPillBar(
                state: state,
                settings: settings,
                onCopyAllText: { [weak self] in self?.copyAllText() },
                onQuickRedact: { [weak self] cat in self?.runQuickRedact(category: cat) },
                onScanQR: { [weak self] in self?.scanQRCode() },
                onExitTextActions: { [weak self] in self?.selectTool(.select); self?.state.statusText = "" },
                onSelectCropSubTool: { [weak self] tool in self?.selectTool(tool) },
                onSelectCropAspect: { [weak self] aspect in
                    guard let self, let canvas = self.scrollView?.canvasView, let doc = canvas.document else { return }
                    self.state.cropAspect = aspect
                    canvas.cropAspectRatio = aspect.ratio(original: doc.baseRect.size)
                },
                onApplyCrop: { [weak self] in
                    self?.scrollView?.canvasView.applyCrop()
                },
                onCancelCrop: { [weak self] in
                    self?.scrollView?.canvasView.cancelCropSession()
                }
            )
        )
        contextual.translatesAutoresizingMaskIntoConstraints = false
        contextual.isHidden = true
        centerContainer.addSubview(contextual)
        self.contextualHost = contextual

        let empty = NSHostingView(
            rootView: Win11EmptyStateView(
                settings: settings,
                autoSaveStore: autoSaveStore,
                state: state,
                onNewSnip: { [weak self] in self?.onRequestNewSnip?() },
                onStartScrolling: { [weak self] in self?.onStartSpecificMode?(.scrolling) },
                onStartOCRQR: { [weak self] in self?.onStartSpecificMode?(.ocrQR) },
                onOpenClipboard: { [weak self] in self?.onOpenClipboard?() },
                onOpenLibrary: { [weak self] in self?.onOpenLibrary?() },
                onOpenRecent: { [weak self] entry in self?.onOpenRecent?(entry) }
            )
        )
        empty.translatesAutoresizingMaskIntoConstraints = false
        centerContainer.addSubview(empty)
        self.emptyHost = empty

        let bottomSep = NSBox()
        bottomSep.boxType = .separator
        bottomSep.translatesAutoresizingMaskIntoConstraints = false
        self.footerSep = bottomSep

        let footer = NSHostingView(
            rootView: Win11StatusFooterView(
                state: state,
                onApplyResize: { [weak self] w, h in self?.applyResize(width: w, height: h) },
                onZoomTo: { [weak self] factor in self?.scrollView?.setZoom(CGFloat(factor)) },
                onZoomFit: { [weak self] in self?.zoomToFit() },
                onRevealFile: { [weak self] in
                    if let url = self?.state.autoSavedURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                },
                dragImageProvider: { [weak self] in
                    guard let self else { return nil }
                    self.scrollView?.canvasView.commitActiveTextIfNeeded()
                    guard let img = self.currentFlattenedImage(),
                          let doc = self.scrollView?.canvasView.document
                    else { return nil }
                    return (img, doc.scaleFactor, doc.createdAt)
                }
            )
        )
        footer.translatesAutoresizingMaskIntoConstraints = false
        self.footerHost = footer

        root.addSubview(topBar)
        root.addSubview(topSep)
        root.addSubview(centerContainer)
        root.addSubview(bottomSep)
        root.addSubview(footer)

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

            sv.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            sv.leadingAnchor.constraint(equalTo: centerContainer.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor),

            contextual.topAnchor.constraint(equalTo: centerContainer.topAnchor, constant: 12),
            contextual.centerXAnchor.constraint(equalTo: centerContainer.centerXAnchor),

            empty.topAnchor.constraint(equalTo: centerContainer.topAnchor),
            empty.leadingAnchor.constraint(equalTo: centerContainer.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: centerContainer.trailingAnchor),
            empty.bottomAnchor.constraint(equalTo: centerContainer.bottomAnchor),

            bottomSep.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomSep.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomSep.bottomAnchor.constraint(equalTo: footer.topAnchor),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        win.contentView = root
        win.initialFirstResponder = sv.canvasView
        win.center()
        self.window = win

        // Observe UndoManager notifications so Undo/Redo toolbar enabled states never lag by one step.
        if let um = win.undoManager {
            let names: [Notification.Name] = [
                .NSUndoManagerDidUndoChange,
                .NSUndoManagerDidRedoChange,
                .NSUndoManagerDidCloseUndoGroup,
            ]
            for name in names {
                let token = NotificationCenter.default.addObserver(forName: name, object: um, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.syncUndoButtonStates()
                    }
                }
                undoObservers.append(token)
            }
        }
    }

    func refreshContextualBar() { updateContextualPillVisibility() }

    private func updateContextualPillVisibility() {
        let show = state.hasDocument && (
            state.activeTool == .liveText
                || state.activeTool == .crop
                || state.activeTool == .cutOutHorizontal
                || state.activeTool == .cutOutVertical
        )
        contextualHost?.isHidden = !show
    }

    private func updateContentVisibility() {
        let hasDoc = state.hasDocument
        scrollView?.isHidden = !hasDoc
        emptyHost?.isHidden = hasDoc
        footerHost?.isHidden = !hasDoc
        footerSep?.isHidden = !hasDoc
        updateContextualPillVisibility()
    }
}
