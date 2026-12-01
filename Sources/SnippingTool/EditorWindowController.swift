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
    var textHasBackdrop: Bool = true
    var backdrop: BackdropPreset = .none
    var isCropping: Bool = false
    var hasSelection: Bool = false
    var isBusyOCR: Bool = false
    var sampledColorHex: String?

    // Popover visibility flags (all driven by @Observable — zero @State macros!)
    var showPenPopover: Bool = false
    var showHighlighterPopover: Bool = false
    var showEraserPopover: Bool = false
    var showShapesPopover: Bool = false
    var showTextPopover: Bool = false
    var showEyedropperPopover: Bool = false
    var showZoomPopover: Bool = false
    var showBackdropPopover: Bool = false
    var showResizePopover: Bool = false

    // Resize popover input fields
    var resizeWidthInput: String = ""
    var resizeHeightInput: String = ""
    var resizeLockAspect: Bool = true

    // Empty-state miniature thumbnails
    var recentThumbnails: [URL: NSImage] = [:]

    func closeAllPopovers() {
        showPenPopover = false
        showHighlighterPopover = false
        showEraserPopover = false
        showShapesPopover = false
        showTextPopover = false
        showEyedropperPopover = false
        showZoomPopover = false
        showBackdropPopover = false
        showResizePopover = false
    }
}

/// Compact drag-out PNG handle embedded in the subtle footer bar.
private final class CompactDragHandleNSView: NSView, NSDraggingSource {
    var imageProvider: (() -> (CGImage, CGFloat, Date)?)?
    private var activePromise: PNGFilePromiseDelegate?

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

/// Reusable color palette grid for Windows 11-style tool popovers.
private struct ColorSwatchGridView: View {
    let colors: [SRGBColor]
    let selected: SRGBColor
    let onSelect: (SRGBColor) -> Void

    private let cols = Array(repeating: GridItem(.fixed(24), spacing: 8), count: 6)

    var body: some View {
        LazyVGrid(columns: cols, spacing: 8) {
            ForEach(colors, id: \.self) { swatch in
                let isSelected = (swatch == selected)
                Button {
                    onSelect(swatch)
                } label: {
                    Circle()
                        .fill(Color(cgColor: swatch.cgColor))
                        .frame(width: 22, height: 22)
                        .overlay(
                            Circle()
                                .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.24), lineWidth: isSelected ? 2.5 : 1)
                        )
                        .scaleEffect(isSelected ? 1.08 : 1.0)
                }
                .buttonStyle(.plain)
            }
        }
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
    let onZoomTo: (Double) -> Void
    let onZoomFit: () -> Void
    let onSelectBackdrop: (BackdropPreset) -> Void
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

            // Mode dropdown (compact like Win11)
            Menu {
                modeMenuItem(.rectangle, title: "Rectangle", symbol: "rectangle.dashed")
                modeMenuItem(.window, title: "Window", symbol: "macwindow")
                modeMenuItem(.fullScreen, title: "Full Screen", symbol: "rectangle.inset.filled")
                modeMenuItem(.freeform, title: "Freeform", symbol: "lasso")
                Divider()
                modeMenuItem(.scrolling, title: "Scrolling Capture", symbol: "arrow.up.arrow.down")
                modeMenuItem(.ocrQR, title: "Instant OCR / QR Scan", symbol: "text.viewfinder")
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: modeSymbol(settings.lastCaptureMode))
                        .font(.system(size: 13))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(height: 30)
                .padding(.horizontal, 8)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Capture Mode")

            // Delay dropdown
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
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                        .font(.system(size: 12.5))
                    if settings.delaySeconds > 0 {
                        Text("\(settings.delaySeconds)s")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(height: 30)
                .padding(.horizontal, 8)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Delay Timer")

            Spacer(minLength: 10)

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

                    // Ballpoint Pen (B / P) + Popover
                    toolbarIconButton(
                        symbol: "pencil.tip",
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
                            Text("Drag across any ink, shape, or text to remove it. Redactions stay protected.")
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

            Spacer(minLength: 10)

            // RIGHT CLUSTER: Clean icon-only Windows 11 actions
            HStack(spacing: 2) {
                if state.hasDocument {
                    // Zoom popover
                    toolbarIconButton(symbol: "magnifyingglass", active: state.showZoomPopover, accentUnderline: nil, help: "Zoom (\(state.zoomPercent)%)") {
                        let next = !state.showZoomPopover
                        state.closeAllPopovers()
                        state.showZoomPopover = next
                    }
                    .popover(isPresented: Binding(get: { state.showZoomPopover }, set: { state.showZoomPopover = $0 }), arrowEdge: .bottom) {
                        zoomPopoverContent
                    }

                    // Backdrop / Pretty Framing popover
                    toolbarIconButton(
                        symbol: "sparkles.rectangle.stack",
                        active: state.backdrop != .none || state.showBackdropPopover,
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

                    // Copy (⌘C) — morphs cleanly to green checkmark when copied
                    toolbarIconButton(
                        symbol: state.justCopiedFlash ? "checkmark" : "doc.on.doc",
                        active: false,
                        accentUnderline: nil,
                        tintOverride: state.justCopiedFlash ? .green : nil,
                        help: "Copy PNG (⌘C) · Option+⌘C for 1× scale"
                    ) {
                        onCopy()
                    }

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
                        Button("Resize Image…", action: onOpenResizePopover)
                        Button("Copy at 1× Scale (⌥⌘C)", action: onCopy1x)
                        if state.autoSavedURL != nil {
                            Button("Reveal in Finder", action: onRevealFile)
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

    private var penPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ballpoint Pen")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ColorSwatchGridView(colors: SRGBColor.penPalette, selected: state.strokeColor) { color in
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
            ColorSwatchGridView(colors: SRGBColor.highlighterPalette, selected: state.highlighterColor) { color in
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
            (.pixelate, "checkerboard.rectangle", "Blur/Pixel (M)"),
            (.magnifier, "plus.magnifyingglass", "Magnifier"),
            (.redact, "rectangle.fill", "Redact (K)"),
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

            Divider()

            ColorSwatchGridView(colors: SRGBColor.penPalette, selected: state.strokeColor) { color in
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
        }
        .padding(14)
        .frame(width: 264)
    }

    private var textPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Text")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ColorSwatchGridView(colors: SRGBColor.penPalette, selected: state.strokeColor) { color in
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
            Toggle("Contrasting pill background", isOn: Binding(
                get: { state.textHasBackdrop },
                set: { state.textHasBackdrop = $0; onToolParamsChanged() }
            ))
            .font(.caption)
        }
        .padding(14)
        .frame(width: 225)
    }

    private var zoomPopoverContent: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button { onZoomTo(max(0.1, state.zoomFactor / 1.25)) } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                Slider(value: Binding(
                    get: { state.zoomFactor },
                    set: { onZoomTo($0) }
                ), in: 0.2...4.0)
                Button { onZoomTo(min(8.0, state.zoomFactor * 1.25)) } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
            }
            HStack {
                Text("\(state.zoomPercent)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Actual Size (100%)") { onZoomTo(1.0) }
                    .controlSize(.small)
                Button("Fit") { onZoomFit() }
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 240)
    }

    private var backdropPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pretty Backdrop Frame")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(BackdropPreset.allCases, id: \.self) { preset in
                    let active = (state.backdrop == preset)
                    Button {
                        onSelectBackdrop(preset)
                    } label: {
                        VStack(spacing: 4) {
                            Group {
                                if preset == .none {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.primary.opacity(0.08))
                                        .overlay(Image(systemName: "nosign").font(.caption).foregroundStyle(.secondary))
                                } else {
                                    let (c1, c2) = preset.gradientColors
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
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(width: 230)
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
        case .magnifier: return "plus.magnifyingglass"
        case .redact: return "rectangle.fill"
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

    private func modeMenuItem(_ mode: CaptureMode, title: String, symbol: String) -> some View {
        Button {
            settings.lastCaptureMode = mode
        } label: {
            Label(title, systemImage: settings.lastCaptureMode == mode ? "checkmark" : symbol)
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

/// Minimal Windows 11-style subtle footer bar with clickable Quick Resize dimensions pill & drag-out grip.
private struct Win11StatusFooterView: View {
    let state: EditorWindowState
    let onApplyResize: (Int, Int) -> Void
    let onRevealFile: () -> Void
    let dragImageProvider: () -> (CGImage, CGFloat, Date)?

    var body: some View {
        HStack(spacing: 12) {
            Button {
                state.resizeWidthInput = "\(state.contentWidth)"
                state.resizeHeightInput = "\(state.contentHeight)"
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

            if let url = state.autoSavedURL {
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

            Text("\(state.zoomPercent)%")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .trailing)

            CompactDragHandleRepresentable(imageProvider: dragImageProvider)
                .frame(width: 22, height: 18)
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(.bar)
    }

    private var resizePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Resize Snip")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Button("50%") {
                    let nw = max(16, state.contentWidth / 2)
                    let nh = max(16, state.contentHeight / 2)
                    state.showResizePopover = false
                    onApplyResize(nw, nh)
                }
                .controlSize(.small)

                if state.scaleFactor > 1.01 {
                    Button("1× Logical") {
                        let nw = max(16, Int((CGFloat(state.contentWidth) / state.scaleFactor).rounded()))
                        let nh = max(16, Int((CGFloat(state.contentHeight) / state.scaleFactor).rounded()))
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
                        if state.resizeLockAspect, let w = Int(newVal), w > 0, state.contentWidth > 0 {
                            let h = max(1, Int((Double(w) * Double(state.contentHeight) / Double(state.contentWidth)).rounded()))
                            state.resizeHeightInput = "\(h)"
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
                        if state.resizeLockAspect, let h = Int(newVal), h > 0, state.contentHeight > 0 {
                            let w = max(1, Int((Double(h) * Double(state.contentWidth) / Double(state.contentHeight)).rounded()))
                            state.resizeWidthInput = "\(w)"
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 72)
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
                    if let w = Int(state.resizeWidthInput), let h = Int(state.resizeHeightInput), w >= 8, h >= 8 {
                        state.showResizePopover = false
                        onApplyResize(w, h)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 230)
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

    var onRequestNewSnip: (() -> Void)?
    var onStartSpecificMode: ((CaptureMode) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenFile: (() -> Void)?
    var onOpenClipboard: (() -> Void)?
    var onRepeatLastArea: (() -> Void)?
    var onOpenLibrary: (() -> Void)?
    var onPinImage: ((CGImage, CGFloat, Date) -> Void)?
    var onAddCapture: ((EditorWindowController, ImageTransforms.CompositeDirection) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    var onClosed: ((EditorWindowController) -> Void)?

    var isVisible: Bool { window?.isVisible == true }
    var nsWindow: NSWindow? { window }

    init(settings: SettingsStore, autoSaveStore: AutoSaveStore, clipboardService: ClipboardService) {
        self.settings = settings
        self.autoSaveStore = autoSaveStore
        self.clipboardService = clipboardService
        super.init()
    }

    func prepareWindowForTabbing() -> NSWindow {
        ensureWindow()
        return window!
    }

    func showEmptyOrCurrent() {
        ensureWindow()
        loadRecentThumbnails()
        updateContentVisibility()
        showAndActivate()
    }

    func openDocument(_ document: SnipDocument, autoSavedURL: URL?, copiedChangeCount: Int?) {
        ensureWindow()
        window?.undoManager?.removeAllActions()
        state.closeAllPopovers()
        state.autoSavedURL = autoSavedURL
        state.lastWriteChangeCount = copiedChangeCount
        state.isDirtySinceLastCopy = false
        state.copiedBadgeText = copiedChangeCount != nil ? "Copied ✓" : ""
        state.statusText = ""
        state.sampledColorHex = nil
        state.activeTool = .pen
        state.backdrop = document.backdrop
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

    // MARK: - Core Actions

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
        state.justCopiedFlash = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            self?.state.justCopiedFlash = false
        }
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
            state.statusText = "Saved \(saved.lastPathComponent)"
        }
    }

    func pinCurrent() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let rendered = currentFlattenedImage(), let doc = scrollView?.canvasView.document else { return }
        onPinImage?(rendered, doc.scaleFactor, doc.createdAt)
    }

    func applyResize(width: Int, height: Int) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let doc = scrollView?.canvasView.document,
              let content = DocumentRenderer.renderContent(doc),
              let resized = ImageEncoder.resize(content, width: width, height: height)
        else { return }
        let newScale: CGFloat = (width <= Int((CGFloat(content.width) / max(1, doc.scaleFactor)).rounded())) ? 1.0 : doc.scaleFactor
        scrollView?.canvasView.replaceWholeDocument(with: resized, newScaleFactor: newScale, actionName: "Resize Image")
        state.statusText = "Resized to \(width) × \(height) px"
        DispatchQueue.main.async { [weak self] in self?.scrollView?.zoomToFit() }
    }

    func appendCompositeImage(_ addition: CGImage, direction: ImageTransforms.CompositeDirection) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let doc = scrollView?.canvasView.document,
              let primary = DocumentRenderer.renderContent(doc),
              let combined = ImageTransforms.composite(primary: primary, addition: addition, direction: direction, gapPx: Int(12 * doc.scaleFactor))
        else { return }
        scrollView?.canvasView.replaceWholeDocument(with: combined, actionName: "Add Capture")
        state.statusText = "Combined into \(combined.width) × \(combined.height) px"
        DispatchQueue.main.async { [weak self] in self?.scrollView?.zoomToFit() }
    }

    func pasteClipboardSideBySide(direction: ImageTransforms.CompositeDirection) {
        guard let img = Self.readImageFromGeneralPasteboard() else {
            state.statusText = "No image on clipboard"
            return
        }
        appendCompositeImage(img, direction: direction)
    }

    static func readImageFromGeneralPasteboard() -> CGImage? {
        let pb = NSPasteboard.general
        if let png = pb.data(forType: .png), let raw = ImageEncoder.decodeImage(png) {
            return ImageEncoder.convertToSRGB(raw)
        }
        if let tiff = pb.data(forType: .tiff), let raw = ImageEncoder.decodeImage(tiff) {
            return ImageEncoder.convertToSRGB(raw)
        }
        if let nsImg = NSImage(pasteboard: pb), let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return ImageEncoder.convertToSRGB(cg)
        }
        return nil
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

    // MARK: - Windows 11 Text Actions (OCR, Live Text, Quick Redact, QR)

    func copyAllText() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage() else { return }
        state.isBusyOCR = true
        state.statusText = "Recognizing text…"
        let removeBreaks = settings.ocrRemoveLineBreaks
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isBusyOCR = false }
            do {
                let text = try await self.ocrService.extractTranscript(from: flattened, removeLineBreaks: removeBreaks)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self.state.statusText = "Copied \(text.count) characters of text"
            } catch {
                self.state.statusText = error.localizedDescription
            }
        }
    }

    func scanQRCode() {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage() else { return }
        state.isBusyOCR = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isBusyOCR = false }
            if let qr = await self.ocrService.detectQRCode(in: flattened) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(qr, forType: .string)
                self.state.statusText = "Copied QR: \(qr)"
            } else {
                self.state.statusText = "No QR code detected"
            }
        }
    }

    func toggleTextActionsMode() {
        guard let canvas = scrollView?.canvasView else { return }
        if state.activeTool == .liveText {
            selectTool(.select)
            state.statusText = ""
            return
        }
        canvas.commitActiveTextIfNeeded()
        guard let flattened = currentFlattenedImage() else { return }
        state.isBusyOCR = true
        state.statusText = "Scanning text…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isBusyOCR = false }
            do {
                let analysis = try await self.ocrService.analyzeForLiveText(flattened)
                self.selectTool(.liveText)
                self.scrollView?.canvasView.setLiveTextAnalysis(analysis)
                self.state.statusText = "Text Actions active — select text or click Copy all text / Quick redact"
            } catch {
                self.selectTool(.liveText)
                self.state.statusText = error.localizedDescription
            }
        }
    }

    func runQuickRedact(category: QuickRedactCategory) {
        scrollView?.canvasView.commitActiveTextIfNeeded()
        guard let doc = scrollView?.canvasView.document,
              let flattenedContent = DocumentRenderer.renderContent(doc)
        else { return }
        let cropOrigin = doc.cropRect?.rect.origin ?? .zero
        state.isBusyOCR = true
        state.statusText = "Scanning for sensitive info…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.state.isBusyOCR = false }
            do {
                let rects = try await self.ocrService.detectQuickRedactRects(
                    in: flattenedContent,
                    category: category,
                    cropOrigin: cropOrigin
                )
                if rects.isEmpty {
                    self.state.statusText = "No matching items detected"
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
        let anchor = NSRect(x: contentView.bounds.maxX - 70, y: contentView.bounds.maxY - 40, width: 20, height: 20)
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

    // MARK: - Tool Wiring & Layout

    private func selectTool(_ tool: EditorTool) {
        state.activeTool = tool
        if tool.isShapeOrCallout {
            state.lastShapeTool = tool
        }
        scrollView?.canvasView.activeTool = tool
        applyToolSettingsToCanvas()
        updateContextualPillVisibility()
    }

    private func applyToolSettingsToCanvas() {
        guard let canvas = scrollView?.canvasView else { return }
        canvas.strokeColor = state.strokeColor
        canvas.highlighterColor = state.highlighterColor
        canvas.strokeWidthPt = CGFloat(state.strokeWidthPt)
        canvas.highlighterWidthPt = CGFloat(state.highlighterWidthPt)
        canvas.textFontSizePt = CGFloat(state.textFontSizePt)
        canvas.shapeFilled = state.shapeFilled
        canvas.textHasBackdrop = state.textHasBackdrop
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
        let totalSize = doc.pixelSize
        let contentSize = doc.contentPixelSize
        state.pixelWidth = Int(totalSize.width)
        state.pixelHeight = Int(totalSize.height)
        state.contentWidth = Int(contentSize.width)
        state.contentHeight = Int(contentSize.height)
        state.scaleFactor = doc.scaleFactor
        state.backdrop = doc.backdrop
        state.canUndo = window?.undoManager?.canUndo ?? false
        state.canRedo = window?.undoManager?.canRedo ?? false
        if isUserEdit {
            state.isDirtySinceLastCopy = true
            state.copiedBadgeText = "Edited · ⌘C"
        }
    }

    private func loadRecentThumbnails() {
        for entry in autoSaveStore.recents.prefix(5) where state.recentThumbnails[entry.fileURL] == nil {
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
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 660, height: 420)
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
                onZoomTo: { [weak self] factor in self?.scrollView?.setZoom(CGFloat(factor)) },
                onZoomFit: { [weak self] in self?.zoomToFit() },
                onSelectBackdrop: { [weak self] preset in
                    self?.state.backdrop = preset
                    self?.scrollView?.canvasView.setBackdrop(preset)
                    DispatchQueue.main.async { self?.scrollView?.zoomToFit() }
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

        let centerContainer = NSView()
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
            self.window?.close()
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
                onApplyCrop: { [weak self] in
                    self?.scrollView?.canvasView.applyCrop()
                    self?.selectTool(.select)
                },
                onCancelCrop: { [weak self] in
                    self?.scrollView?.canvasView.cancelCropSession()
                    self?.selectTool(.select)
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
                onOpenRecent: { [weak self] entry in self?.openRecent(entry) }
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
                onRevealFile: { [weak self] in
                    if let url = self?.state.autoSavedURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                },
                dragImageProvider: { [weak self] in
                    guard let self,
                          let img = self.currentFlattenedImage(),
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
        win.center()
        self.window = win
    }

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
