import AppKit
import CoreGraphics
import CoreImage
import Foundation
import QuartzCore
import SnipCore
import VisionKit

enum EditorTool: String, CaseIterable {
    case select
    case pen
    case highlighter
    case eraser
    case arrow
    case line
    case rectangle
    case ellipse
    case counter
    case pixelate
    case blur
    case spotlight
    case magnifier
    case text
    case redact
    case redactOutside
    case crop
    case cutOutHorizontal
    case cutOutVertical
    case liveText
    case eyedropper

    var isShapeOrCallout: Bool {
        switch self {
        case .arrow, .line, .rectangle, .ellipse, .counter, .pixelate, .blur, .spotlight, .magnifier, .redact, .redactOutside:
            return true
        default:
            return false
        }
    }
}

/// Centered clip view so zoomed-out snips sit cleanly centered inside the NSScrollView.
private final class CenteredClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let docView = documentView else { return rect }
        let docFrame = docView.frame
        if rect.width > docFrame.width {
            rect.origin.x = floor((docFrame.width - rect.width) * 0.5)
        }
        if rect.height > docFrame.height {
            rect.origin.y = floor((docFrame.height - rect.height) * 0.5)
        }
        return rect
    }
}

/// Interactive AppKit document canvas using a single shared CoreGraphics renderer (`DocumentRenderer`),
/// a live `CAShapeLayer` for active gestures, editing handles, in-place `NSTextView`, interactive Crop
/// and Cut-Out strip tools, single-key Shottr tool shortcuts, Tab-to-copy-HEX, and VisionKit Live Text.
final class EditorCanvasDocumentView: NSView, NSTextViewDelegate {
    private let checkerLayer = CALayer()
    private let compositeLayer = CALayer()
    private let liveLayer = CAShapeLayer()
    private let liveFillLayer = CAShapeLayer()
    private let liveImageLayer = CALayer()
    private let selectionLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    private let cropScrimLayer = CAShapeLayer()
    private let cropBorderLayer = CAShapeLayer()
    private let cropSizeLabelLayer = CATextLayer()

    private var activeTextView: NSTextView?
    private var activeTextOriginPx: CGPoint?
    private var editingExistingTextID: UUID?
    private var editingExistingTextOriginal: Annotation?
    private var liveTextOverlayView: ImageAnalysisOverlayView?
    private var lastHoveredViewPoint: CGPoint?

    private(set) var document: SnipDocument?
    private(set) var documentRevision: UInt64 = 0
    private(set) var renderedComposite: CGImage?
    private(set) var selectedAnnotationID: UUID?

    /// Cached composite rendered without the currently dragged annotation so 5K + Backdrop drags stay 120 fps.
    private var dragBaseComposite: CGImage?
    private var dragPreviewAnnotation: Annotation?

    var activeTool: EditorTool = .pen {
        didSet {
            commitActiveTextIfNeeded()
            if oldValue == .crop && activeTool != .crop {
                // Unconditionally clear crop preview state and re-render the real cropped/backdrop image.
                pendingCropRectPx = nil
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cropScrimLayer.isHidden = true
                cropBorderLayer.isHidden = true
                cropSizeLabelLayer.isHidden = true
                CATransaction.commit()
                onCropStateChanged?(false)
                rerenderComposite(isUserEdit: false)
            }
            if activeTool == .crop && oldValue != .crop {
                beginCropSession()
            }
            if activeTool != .select && activeTool != oldValue {
                selectedAnnotationID = nil
                onSelectionChanged?(nil)
            }
            updateLiveTextOverlayInteractivity()
            updateSelectionChrome()
            window?.invalidateCursorRects(for: self)
        }
    }

    var strokeColor: SRGBColor = .red
    var highlighterColor: SRGBColor = .yellow
    var strokeWidthPt: CGFloat = 3.5
    var highlighterWidthPt: CGFloat = 18.0
    var textFontSizePt: CGFloat = 18.0
    var shapeFill: SRGBColor?
    var textBackground: TextBackground = .auto

    /// Width divided by height that the crop is held to, or `nil` for a free crop.
    var cropAspectRatio: CGFloat? {
        didSet {
            guard activeTool == .crop, let rect = pendingCropRectPx else { return }
            pendingCropRectPx = CropGeometry.fitted(rect, aspect: cropAspectRatio)
            updateCropOverlay()
        }
    }

    /// Area shown while cropping: the picture plus a margin, so the crop can be widened past its edges.
    private var cropStagePx: CGRect = .zero

    /// Slider drags and color-panel updates with the same key fold into one undo step.
    private var coalescing: (key: String, revision: UInt64)?

    private enum ActiveDrag {
        case none
        case pen(points: [CGPoint])
        case highlighter(points: [CGPoint], start: CGPoint, blend: HighlighterBlendMode)
        case shape(kind: ShapeKind, anchor: CGPoint, start: CGPoint, current: CGPoint)
        case rectTool(tool: EditorTool, start: CGPoint, current: CGPoint)
        case magnifier(center: CGPoint, radius: CGFloat)
        case cutOut(isHorizontal: Bool, startPx: CGPoint, currentPx: CGPoint)
        case eraser(lastPx: CGPoint, erasedAny: Bool, beforeSnapshot: DocumentSnapshot)
        case moveAnnotation(id: UUID, original: Annotation, startPx: CGPoint, beforeSnapshot: DocumentSnapshot, moved: Bool)
        case resizeHandle(id: UUID, handle: ResizeHandle, original: Annotation, beforeSnapshot: DocumentSnapshot, resized: Bool)
        case cropMove(startPx: CGPoint, initialRect: CGRect)
        case cropResize(handle: RectHandle, initialRect: CGRect)
        case cropNew(startPx: CGPoint)
    }

    private var activeDrag: ActiveDrag = .none
    private(set) var pendingCropRectPx: CGRect?

    var onDocumentChanged: ((_ isUserEdit: Bool) -> Void)?
    var onSelectionChanged: ((UUID?) -> Void)?
    var onCropStateChanged: ((Bool) -> Void)?
    /// The visible canvas changed size (crop, image dragged over the edge), so a fitted zoom should refit.
    var onCanvasResized: (() -> Void)?
    var onEyedropperSampled: ((SRGBColor, String) -> Void)?
    var onShortcutToolSelected: ((EditorTool) -> Void)?
    var onEscapeEmptyPressed: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let root = CALayer()
        root.isGeometryFlipped = true
        self.layer = root

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        checkerLayer.backgroundColor = Self.makeCheckerPatternColor().cgColor
        checkerLayer.shadowColor = NSColor.black.cgColor
        checkerLayer.shadowOpacity = 0.24
        checkerLayer.shadowRadius = 14
        checkerLayer.shadowOffset = CGSize(width: 0, height: 4)
        root.addSublayer(checkerLayer)

        compositeLayer.contentsGravity = .resize
        checkerLayer.addSublayer(compositeLayer)

        liveLayer.fillColor = NSColor.clear.cgColor
        liveLayer.lineCap = .round
        liveLayer.lineJoin = .round
        root.addSublayer(liveLayer)

        liveImageLayer.contentsGravity = .resize
        liveImageLayer.isHidden = true
        root.insertSublayer(liveImageLayer, below: liveLayer)

        liveFillLayer.fillColor = NSColor.clear.cgColor
        liveFillLayer.strokeColor = nil
        root.addSublayer(liveFillLayer)

        selectionLayer.fillColor = NSColor.clear.cgColor
        selectionLayer.strokeColor = NSColor.controlAccentColor.cgColor
        selectionLayer.lineWidth = 1.5
        selectionLayer.lineDashPattern = [4, 3]
        root.addSublayer(selectionLayer)

        handleLayer.fillColor = NSColor.white.cgColor
        handleLayer.strokeColor = NSColor.controlAccentColor.cgColor
        handleLayer.lineWidth = 1.5
        root.addSublayer(handleLayer)

        cropScrimLayer.fillRule = .evenOdd
        cropScrimLayer.fillColor = NSColor(calibratedWhite: 0, alpha: 0.48).cgColor
        cropScrimLayer.isHidden = true
        root.addSublayer(cropScrimLayer)

        cropBorderLayer.fillColor = NSColor.clear.cgColor
        cropBorderLayer.strokeColor = NSColor.white.cgColor
        cropBorderLayer.lineWidth = 2.0
        cropBorderLayer.isHidden = true
        root.addSublayer(cropBorderLayer)

        cropSizeLabelLayer.fontSize = 11
        cropSizeLabelLayer.alignmentMode = .center
        cropSizeLabelLayer.foregroundColor = NSColor.white.cgColor
        cropSizeLabelLayer.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.82).cgColor
        cropSizeLabelLayer.cornerRadius = 5
        cropSizeLabelLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        cropSizeLabelLayer.isHidden = true
        root.addSublayer(cropSizeLabelLayer)

        CATransaction.commit()

        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: - Coordinate Conversion (View Points <-> SnipPixel Base Coordinates)

    private var currentCropOriginPx: CGPoint {
        if activeTool == .crop { return cropStagePx.origin }
        return document?.contentRect.origin ?? .zero
    }

    private var backdropPadPx: CGFloat {
        guard let doc = document, activeTool != .crop, doc.backdrop.isVisible else { return 0 }
        return DocumentRenderer.backdropPaddingPx(forContentSize: doc.contentPixelSize, scaleFactor: doc.scaleFactor, style: doc.backdrop)
    }

    private var scaleFactor: CGFloat {
        max(1.0, document?.scaleFactor ?? 1.0)
    }

    private func viewPointToSnipPixel(_ pt: CGPoint) -> CGPoint {
        let origin = currentCropOriginPx
        let pad = backdropPadPx
        return CGPoint(
            x: pt.x * scaleFactor - pad + origin.x,
            y: pt.y * scaleFactor - pad + origin.y
        )
    }

    private func snipPixelToViewPoint(_ px: CGPoint) -> CGPoint {
        let origin = currentCropOriginPx
        let pad = backdropPadPx
        return CGPoint(
            x: (px.x - origin.x + pad) / scaleFactor,
            y: (px.y - origin.y + pad) / scaleFactor
        )
    }

    private func snipPixelRectToViewRect(_ pxRect: CGRect) -> CGRect {
        let origin = currentCropOriginPx
        let pad = backdropPadPx
        return CGRect(
            x: (pxRect.minX - origin.x + pad) / scaleFactor,
            y: (pxRect.minY - origin.y + pad) / scaleFactor,
            width: pxRect.width / scaleFactor,
            height: pxRect.height / scaleFactor
        )
    }

    // MARK: - Document Loading & Rendering

    func loadDocument(_ doc: SnipDocument) {
        commitActiveTextIfNeeded()
        pendingCropRectPx = nil
        dragBaseComposite = nil
        dragPreviewAnnotation = nil
        if activeTool == .crop {
            activeTool = .select
        }
        selectedAnnotationID = nil
        document = doc
        documentRevision &+= 1
        clearLiveTextAnalysis()
        rerenderComposite(isUserEdit: false)
    }

    /// Always renders directly from the canonical `SnipDocument` model (with active crop + backdrop),
    /// never exposing the uncropped crop-editing preview cache to Copy / Save / Share / Pin / OCR.
    func renderExportImage() -> CGImage? {
        guard let doc = document else { return nil }
        if activeTool != .crop, let cached = renderedComposite {
            let expected = doc.pixelSize
            if cached.width == Int(expected.width.rounded()) && cached.height == Int(expected.height.rounded()) {
                return cached
            }
        }
        return DocumentRenderer.render(doc)
    }

    func updateMagnificationFiltering(magnification: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        compositeLayer.magnificationFilter = magnification >= 2.0 ? .nearest : .linear
        CATransaction.commit()
    }

    func rerenderComposite(isUserEdit: Bool) {
        guard let doc = document else {
            renderedComposite = nil
            frame = .zero
            return
        }

        var renderDoc = doc
        if activeTool == .crop {
            renderDoc.cropRect = SnipPixelRect(cropStagePx)
            renderDoc.backdrop = .none
        }

        guard let rendered = DocumentRenderer.render(renderDoc) else {
            renderedComposite = nil
            return
        }
        renderedComposite = rendered
        let scale = max(1.0, doc.scaleFactor)

        let logicalSize = NSSize(
            width: CGFloat(rendered.width) / scale,
            height: CGFloat(rendered.height) / scale
        )
        let resized = frame.size != logicalSize
        frame = NSRect(origin: .zero, size: logicalSize)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        checkerLayer.frame = bounds
        compositeLayer.frame = bounds
        compositeLayer.contents = rendered
        compositeLayer.contentsScale = scale
        liveLayer.frame = bounds
        liveFillLayer.frame = bounds
        selectionLayer.frame = bounds
        handleLayer.frame = bounds
        cropScrimLayer.frame = bounds
        cropBorderLayer.frame = bounds
        CATransaction.commit()

        liveTextOverlayView?.frame = bounds
        updateSelectionChrome()
        updateCropOverlay()
        onDocumentChanged?(isUserEdit)
        if resized { onCanvasResized?() }
    }

    // MARK: - Undo / Redo & Whole-Image Mutations

    private func configureUndoLimitsIfNeeded() {
        guard let um = window?.undoManager else { return }
        if um.levelsOfUndo == 0 || um.levelsOfUndo > 25 {
            um.levelsOfUndo = 25
        }
    }

    private func commitSnapshotChange(from before: DocumentSnapshot, actionName: String, coalescingKey: String? = nil) {
        guard let after = document?.snapshot, before != after else { return }
        let continues = coalescingKey != nil && coalescing?.key == coalescingKey && coalescing?.revision == documentRevision
        documentRevision &+= 1
        coalescing = coalescingKey.map { ($0, documentRevision) }
        if !continues {
            configureUndoLimitsIfNeeded()
            registerSnapshotUndo(to: before, actionName: actionName)
        }
        clearLiveTextAnalysis()
        rerenderComposite(isUserEdit: true)
    }

    private func registerSnapshotUndo(to targetSnapshot: DocumentSnapshot, actionName: String) {
        guard let um = window?.undoManager else { return }
        um.registerUndo(withTarget: self) { target in
            guard let current = target.document?.snapshot else { return }
            target.document?.snapshot = targetSnapshot
            target.documentRevision &+= 1
            target.selectedAnnotationID = nil
            target.onSelectionChanged?(nil)
            target.registerSnapshotUndo(to: current, actionName: actionName)
            target.clearLiveTextAnalysis()
            target.rerenderComposite(isUserEdit: true)
        }
        um.setActionName(actionName)
    }

    /// Replaces the document's base image cleanly (used by Resize, Cut Out, and Add Capture/Composite)
    /// while preserving Undo/Redo back to the exact prior `SnipDocument` state (bounded memory).
    func replaceWholeDocument(with newBaseImage: CGImage, newScaleFactor: CGFloat? = nil, actionName: String) {
        guard let previousDoc = document else { return }
        let updatedDoc = SnipDocument(
            id: previousDoc.id,
            baseImage: newBaseImage,
            scaleFactor: newScaleFactor ?? previousDoc.scaleFactor,
            captureMode: previousDoc.captureMode,
            createdAt: previousDoc.createdAt,
            annotations: [],
            cropRect: nil,
            backdrop: previousDoc.backdrop
        )
        configureUndoLimitsIfNeeded()
        // Cap deep whole-bitmap undo chains on massive images (e.g. tall scroll captures) to prevent unbounded RAM growth.
        let imageBytes = previousDoc.baseImage.width * previousDoc.baseImage.height * 4
        if imageBytes > 64 * 1024 * 1024, let um = window?.undoManager {
            um.levelsOfUndo = min(um.levelsOfUndo, 5)
        }
        registerFullDocumentUndo(to: previousDoc, actionName: actionName)
        document = updatedDoc
        documentRevision &+= 1
        selectedAnnotationID = nil
        onSelectionChanged?(nil)
        clearLiveTextAnalysis()
        rerenderComposite(isUserEdit: true)
    }

    private func registerFullDocumentUndo(to previousDoc: SnipDocument, actionName: String) {
        guard let um = window?.undoManager else { return }
        um.registerUndo(withTarget: self) { target in
            guard let current = target.document else { return }
            target.document = previousDoc
            target.documentRevision &+= 1
            target.selectedAnnotationID = nil
            target.onSelectionChanged?(nil)
            target.registerFullDocumentUndo(to: current, actionName: actionName)
            target.clearLiveTextAnalysis()
            target.rerenderComposite(isUserEdit: true)
        }
        um.setActionName(actionName)
    }

    func setBackdrop(_ style: BackdropStyle) {
        guard let doc = document, doc.backdrop != style else { return }
        let before = doc.snapshot
        document?.backdrop = style
        commitSnapshotChange(from: before, actionName: "Backdrop", coalescingKey: "backdrop")
    }

    // MARK: - Selection Editing & Image Layers

    var selectedAnnotation: Annotation? {
        selectedAnnotationID.flatMap { id in document?.annotations.first { $0.id == id } }
    }

    /// Restyles the selected annotation. Calls sharing `key` in a row become one undo step.
    func updateSelection(key: String, _ change: (Annotation) -> Annotation) {
        guard let doc = document, let index = doc.annotations.firstIndex(where: { $0.id == selectedAnnotationID }) else { return }
        let before = doc.snapshot
        document?.annotations[index] = change(doc.annotations[index])
        commitSnapshotChange(from: before, actionName: "Change Style", coalescingKey: "\(key)-\(doc.annotations[index].id)")
        onSelectionChanged?(selectedAnnotationID)
    }

    func duplicateSelection() {
        guard let doc = document, let original = selectedAnnotation else { return }
        let before = doc.snapshot
        let offset = 14 * scaleFactor
        var copy = original.withID(UUID()).translated(by: CGPoint(x: offset, y: offset))
        if case .counter(let id, let center, _, let color, let radius) = copy {
            copy = .counter(id: id, center: center, number: doc.nextCounterNumber, color: color, radiusPx: radius)
        }
        document?.annotations.append(copy)
        select(copy.id)
        commitSnapshotChange(from: before, actionName: "Duplicate")
    }

    /// Swaps the selection with its neighbour among annotations drawn in the same layer.
    func reorderSelection(forward: Bool) {
        guard let doc = document, let selected = selectedAnnotation else { return }
        let peers = doc.annotations.indices.filter { doc.annotations[$0].renderLayerOrder == selected.renderLayerOrder }
        guard let position = peers.firstIndex(where: { doc.annotations[$0].id == selected.id }) else { return }
        let target = position + (forward ? 1 : -1)
        guard peers.indices.contains(target) else { return }
        let before = doc.snapshot
        document?.annotations.swapAt(peers[position], peers[target])
        commitSnapshotChange(from: before, actionName: forward ? "Bring Forward" : "Send Backward")
    }

    private func select(_ id: UUID?) {
        selectedAnnotationID = id
        onSelectionChanged?(id)
        updateSelectionChrome()
    }

    /// Adds a picture as a movable layer at its natural size (shrunk only if larger than the canvas).
    func addImageLayer(_ image: CGImage, imageScale: CGFloat, centeredAt viewPoint: CGPoint? = nil) {
        commitActiveTextIfNeeded()
        onShortcutToolSelected?(.select)
        guard let doc = document else { return }
        let content = doc.contentRect
        let ratio = doc.scaleFactor / max(1, imageScale)
        let natural = CGSize(width: CGFloat(image.width) * ratio, height: CGFloat(image.height) * ratio)
        let fit = min(1, content.width / natural.width, content.height / natural.height)
        let size = CGSize(width: (natural.width * fit).rounded(), height: (natural.height * fit).rounded())
        let visible = visibleRect
        let center = viewPointToSnipPixel(viewPoint ?? CGPoint(x: visible.midX, y: visible.midY))
        let rect = CGRect(
            x: max(content.minX, min(content.maxX - size.width, center.x - size.width * 0.5)).rounded(),
            y: max(content.minY, min(content.maxY - size.height, center.y - size.height * 0.5)).rounded(),
            width: size.width,
            height: size.height
        )
        let before = doc.snapshot
        let layer = Annotation.image(id: UUID(), rect: rect, image: LayerImage(cgImage: image))
        document?.annotations.append(layer)
        select(layer.id)
        commitSnapshotChange(from: before, actionName: "Add Image")
    }

    /// Widens the canvas when an image layer was dropped or stretched past its edge.
    private func growCanvasToFitImage(_ id: UUID) {
        guard let doc = document, case .image(_, let rect, _)? = doc.annotations.first(where: { $0.id == id }) else { return }
        let grown = doc.contentRect.union(rect.standardized).integral
        guard grown != doc.contentRect, ImageEncoder.isSafeBitmapSize(width: Int(grown.width), height: Int(grown.height)) else { return }
        document?.cropRect = SnipPixelRect(grown)
    }

    func appendExternalAnnotations(_ newAnnotations: [Annotation], actionName: String) {
        guard let doc = document, !newAnnotations.isEmpty else { return }
        let before = doc.snapshot
        document?.annotations.append(contentsOf: newAnnotations)
        commitSnapshotChange(from: before, actionName: actionName)
    }

    func eraseAllInkAndShapes() {
        guard let doc = document else { return }
        let before = doc.snapshot
        let kept = doc.annotations.filter { $0.isProtectedFromEraser }
        guard kept.count != doc.annotations.count else { return }
        document?.annotations = kept
        selectedAnnotationID = nil
        onSelectionChanged?(nil)
        commitSnapshotChange(from: before, actionName: "Erase All Ink")
    }

    func deleteSelectedAnnotation() {
        guard let selID = selectedAnnotationID, let doc = document else { return }
        let before = doc.snapshot
        document?.annotations.removeAll { $0.id == selID }
        selectedAnnotationID = nil
        onSelectionChanged?(nil)
        commitSnapshotChange(from: before, actionName: "Delete Annotation")
    }

    // MARK: - Crop Workflow

    func beginCropSession() {
        guard let doc = document else { return }
        let picture = doc.baseRect.union(doc.contentRect).integral
        let margin = (max(picture.width, picture.height) * 0.12).rounded()
        let roomy = picture.insetBy(dx: -margin, dy: -margin)
        cropStagePx = ImageEncoder.isSafeBitmapSize(width: Int(roomy.width), height: Int(roomy.height)) ? roomy : picture
        pendingCropRectPx = CropGeometry.fitted(doc.contentRect, aspect: cropAspectRatio)
        rerenderComposite(isUserEdit: false)
        onCropStateChanged?(true)
    }

    func applyCrop() {
        guard let doc = document, let cropPx = pendingCropRectPx else {
            cancelCropSession()
            return
        }
        let rounded = CGRect(
            x: cropPx.minX.rounded(), y: cropPx.minY.rounded(), width: cropPx.width.rounded(), height: cropPx.height.rounded()
        )
        let clamped = rounded.intersection(cropStagePx)
        guard !clamped.isNull, clamped.width >= 4, clamped.height >= 4 else {
            cancelCropSession()
            return
        }
        let before = doc.snapshot
        document?.cropRect = (clamped == doc.baseRect) ? nil : SnipPixelRect(clamped)
        // Leaving `.crop` unconditionally clears crop layers, updates state, and re-renders the real cropped+backdrop image.
        activeTool = .select
        onShortcutToolSelected?(.select)
        commitSnapshotChange(from: before, actionName: "Crop")
    }

    func cancelCropSession() {
        pendingCropRectPx = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cropScrimLayer.isHidden = true
        cropBorderLayer.isHidden = true
        cropSizeLabelLayer.isHidden = true
        CATransaction.commit()
        if activeTool == .crop {
            activeTool = .select
            onShortcutToolSelected?(.select)
        } else {
            onCropStateChanged?(false)
            rerenderComposite(isUserEdit: false)
        }
    }

    private func updateCropOverlay() {
        guard activeTool == .crop, let cropPx = pendingCropRectPx else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cropScrimLayer.isHidden = true
            cropBorderLayer.isHidden = true
            cropSizeLabelLayer.isHidden = true
            CATransaction.commit()
            return
        }

        let cropView = snipPixelRectToViewRect(cropPx)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cropScrimLayer.isHidden = false
        cropBorderLayer.isHidden = false
        cropSizeLabelLayer.isHidden = false

        let scrim = CGMutablePath()
        scrim.addRect(bounds)
        scrim.addRect(cropView)
        cropScrimLayer.path = scrim

        let border = CGMutablePath()
        border.addRect(cropView)
        // 4 corner handles + 4 mid-edge handles
        let hs: CGFloat = 8
        let corners = [
            CGPoint(x: cropView.minX, y: cropView.minY),
            CGPoint(x: cropView.maxX, y: cropView.minY),
            CGPoint(x: cropView.minX, y: cropView.maxY),
            CGPoint(x: cropView.maxX, y: cropView.maxY),
        ]
        for c in corners {
            border.addRect(CGRect(x: c.x - hs * 0.5, y: c.y - hs * 0.5, width: hs, height: hs))
        }
        // Horizontal mid-edge bars (top & bottom)
        border.addRect(CGRect(x: cropView.midX - 10, y: cropView.minY - 2.5, width: 20, height: 5))
        border.addRect(CGRect(x: cropView.midX - 10, y: cropView.maxY - 2.5, width: 20, height: 5))
        // Vertical mid-edge bars (left & right)
        border.addRect(CGRect(x: cropView.minX - 2.5, y: cropView.midY - 10, width: 5, height: 20))
        border.addRect(CGRect(x: cropView.maxX - 2.5, y: cropView.midY - 10, width: 5, height: 20))
        cropBorderLayer.path = border

        // Live pixel dimensions pill above/inside the crop rectangle
        let pw = Int(cropPx.width.rounded())
        let ph = Int(cropPx.height.rounded())
        cropSizeLabelLayer.string = "\(pw) × \(ph) px"
        let pillW: CGFloat = 96
        let pillH: CGFloat = 20
        let pillX = max(4, min(bounds.width - pillW - 4, cropView.midX - pillW * 0.5))
        let pillY = cropView.minY > pillH + 10 ? (cropView.minY - pillH - 6) : (cropView.minY + 8)
        cropSizeLabelLayer.frame = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        CATransaction.commit()
    }

    // MARK: - Live Text Overlay

    func setLiveTextAnalysis(_ analysis: ImageAnalysis?) {
        if let analysis {
            let overlay: ImageAnalysisOverlayView
            if let existing = liveTextOverlayView {
                overlay = existing
            } else {
                overlay = ImageAnalysisOverlayView(frame: bounds)
                overlay.autoresizingMask = [.width, .height]
                overlay.trackingImageView = nil
                addSubview(overlay)
                liveTextOverlayView = overlay
            }
            overlay.frame = bounds
            overlay.analysis = analysis
            updateLiveTextOverlayInteractivity()
        } else {
            clearLiveTextAnalysis()
        }
    }

    func clearLiveTextAnalysis() {
        liveTextOverlayView?.analysis = nil
        liveTextOverlayView?.removeFromSuperview()
        liveTextOverlayView = nil
    }

    private func updateLiveTextOverlayInteractivity() {
        guard let overlay = liveTextOverlayView else { return }
        let enabled = (activeTool == .liveText)
        overlay.isHidden = !enabled
        overlay.preferredInteractionTypes = enabled ? [.textSelection, .dataDetectors] : []
    }

    // MARK: - Cursor & Keyboard Handling (Shottr Single-Key Shortcuts + Tab HEX Copy)

    override func resetCursorRects() {
        let cursor: NSCursor
        switch activeTool {
        case .select: cursor = .arrow
        case .text, .liveText: cursor = .iBeam
        case .cutOutHorizontal: cursor = .resizeUpDown
        case .cutOutVertical: cursor = .resizeLeftRight
        default: cursor = .crosshair
        }
        addCursorRect(bounds, cursor: cursor)
    }

    override func mouseMoved(with event: NSEvent) {
        lastHoveredViewPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseExited(with event: NSEvent) {
        lastHoveredViewPoint = nil
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])

        // Plain Tab over an active pixel copies exact sRGB HEX color (Shottr favorite), while
        // Shift+Tab or Tab outside canvas preserves standard macOS keyboard focus traversal.
        if event.keyCode == 48 && mods.isEmpty {
            if let pt = lastHoveredViewPoint, bounds.contains(pt) {
                sampleEyedropper(atViewPoint: pt)
                return
            }
        }

        if activeTool == .crop {
            if event.keyCode == 36 || event.keyCode == 76 {
                applyCrop()
                return
            }
            if event.keyCode == 53 {
                cancelCropSession()
                return
            }
        }

        if event.keyCode == 51 || event.keyCode == 117 {
            if selectedAnnotationID != nil {
                deleteSelectedAnnotation()
                return
            }
        }

        // Arrow keys nudge the currently selected annotation (1 pt, or 10 pt with Shift).
        if let selID = selectedAnnotationID,
           mods.subtracting([.shift]).isEmpty,
           let nudge = Self.nudgeVector(forKeyCode: event.keyCode)
        {
            let step = (mods.contains(.shift) ? 10.0 : 1.0) * scaleFactor
            nudgeSelectedAnnotation(id: selID, deltaPx: CGPoint(x: nudge.x * step, y: nudge.y * step))
            return
        }

        if event.keyCode == 53 { // Escape
            if selectedAnnotationID != nil {
                selectedAnnotationID = nil
                onSelectionChanged?(nil)
                updateSelectionChrome()
                return
            }
            if activeTool == .cutOutHorizontal || activeTool == .cutOutVertical || activeTool == .liveText {
                onShortcutToolSelected?(.select)
                return
            }
            onEscapeEmptyPressed?()
            return
        }

        // Single-key tool shortcuts (when no Cmd/Ctrl/Option modifiers are held).
        let cmdCtrlOpt = event.modifierFlags.intersection([.command, .control, .option])
        if cmdCtrlOpt.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased() {
            let mapped: EditorTool?
            switch ch {
            case "v": mapped = .select
            case "b", "p": mapped = .pen
            case "h": mapped = .highlighter
            case "e": mapped = .eraser
            case "a": mapped = .arrow
            case "l": mapped = .line
            case "r": mapped = .rectangle
            case "o": mapped = .ellipse
            case "n": mapped = .counter
            case "m": mapped = .pixelate
            case "u": mapped = .blur
            case "x": mapped = .redactOutside
            case "s": mapped = .spotlight
            case "z": mapped = .magnifier
            case "k": mapped = .redact
            case "t": mapped = .text
            case "c": mapped = .crop
            case "i": mapped = .eyedropper
            default: mapped = nil
            }
            if let mapped {
                onShortcutToolSelected?(mapped)
                return
            }
        }

        super.keyDown(with: event)
    }

    private static func nudgeVector(forKeyCode keyCode: UInt16) -> CGPoint? {
        switch keyCode {
        case 123: return CGPoint(x: -1, y: 0) // Left
        case 124: return CGPoint(x: 1, y: 0)  // Right
        case 125: return CGPoint(x: 0, y: 1)  // Down (flipped coords)
        case 126: return CGPoint(x: 0, y: -1) // Up
        default: return nil
        }
    }

    private func nudgeSelectedAnnotation(id: UUID, deltaPx: CGPoint) {
        guard let doc = document,
              let idx = doc.annotations.firstIndex(where: { $0.id == id })
        else { return }
        let before = doc.snapshot
        let moved = doc.annotations[idx].translated(by: deltaPx)
        document?.annotations[idx] = moved
        commitSnapshotChange(from: before, actionName: "Nudge Annotation")
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        guard document != nil else { return }
        window?.makeFirstResponder(self)

        if let tv = activeTextView {
            let pt = convert(event.locationInWindow, from: nil)
            if !tv.frame.contains(pt) {
                commitActiveTextIfNeeded()
            } else {
                return
            }
        }

        if activeTool == .liveText { return }

        let viewPt = convert(event.locationInWindow, from: nil)
        lastHoveredViewPoint = viewPt
        let pxPt = viewPointToSnipPixel(viewPt)

        if activeTool == .eyedropper {
            sampleEyedropper(atViewPoint: viewPt)
            return
        }

        if activeTool == .cutOutHorizontal || activeTool == .cutOutVertical {
            activeDrag = .cutOut(isHorizontal: activeTool == .cutOutHorizontal, startPx: pxPt, currentPx: pxPt)
            updateLivePreview()
            return
        }

        if activeTool == .crop, let cropPx = pendingCropRectPx {
            if let handle = RectHandle.hit(at: pxPt, in: cropPx, radius: 13 * scaleFactor / max(0.25, enclosingScrollView?.magnification ?? 1)) {
                activeDrag = .cropResize(handle: handle, initialRect: cropPx)
            } else if cropPx.contains(pxPt) {
                activeDrag = .cropMove(startPx: pxPt, initialRect: cropPx)
            } else {
                activeDrag = .cropNew(startPx: pxPt)
            }
            return
        }

        // Handle resize drag on currently selected annotation
        if let selID = selectedAnnotationID,
           let ann = document?.annotations.first(where: { $0.id == selID }),
           let handle = hitTestAnnotationHandle(atPx: pxPt, annotation: ann),
           let before = document?.snapshot
        {
            dragBaseComposite = nil
            dragPreviewAnnotation = nil
            activeDrag = .resizeHandle(id: selID, handle: handle, original: ann, beforeSnapshot: before, resized: false)
            return
        }

        if activeTool == .select {
            if let hit = hitTestTopAnnotation(atPx: pxPt), let before = document?.snapshot {
                // Double-clicking an existing Text annotation opens it for in-place re-editing.
                if event.clickCount == 2, case .text(let tid, let origin, let existingStr, let color, let fontSizePx, _) = hit {
                    beginReeditingText(id: tid, original: hit, originPx: origin, text: existingStr, color: color, fontSizePx: fontSizePx)
                    return
                }
                selectedAnnotationID = hit.id
                onSelectionChanged?(hit.id)
                updateSelectionChrome()
                dragBaseComposite = nil
                dragPreviewAnnotation = nil
                activeDrag = .moveAnnotation(id: hit.id, original: hit, startPx: pxPt, beforeSnapshot: before, moved: false)
            } else {
                selectedAnnotationID = nil
                onSelectionChanged?(nil)
                updateSelectionChrome()
            }
            return
        }

        // In drawing tools, resize handles (checked above) let you tweak the just-drawn shape immediately,
        // while dragging anywhere else starts a new shape cleanly without hijacking prior annotations.

        let scale = scaleFactor
        switch activeTool {
        case .pen:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            NSEvent.isMouseCoalescingEnabled = false
            activeDrag = .pen(points: [pxPt])
            updateLivePreview()

        case .highlighter:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            NSEvent.isMouseCoalescingEnabled = false
            let sourceImg = renderedComposite ?? document!.baseImage
            let samplePt = CGPoint(x: viewPt.x * scale, y: viewPt.y * scale)
            let blend = StrokeGeometry.recommendHighlighterBlendMode(in: sourceImg, around: samplePt)
            activeDrag = .highlighter(points: [pxPt], start: pxPt, blend: blend)
            updateLivePreview()

        case .eraser:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            guard let before = document?.snapshot else { return }
            let hit = eraseAnnotationsIntersecting(from: pxPt, to: pxPt)
            activeDrag = .eraser(lastPx: pxPt, erasedAny: hit, beforeSnapshot: before)

        case .arrow:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            activeDrag = .shape(kind: .arrow, anchor: pxPt, start: pxPt, current: pxPt)

        case .line:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            activeDrag = .shape(kind: .line, anchor: pxPt, start: pxPt, current: pxPt)

        case .rectangle:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            activeDrag = .shape(kind: .rectangle, anchor: pxPt, start: pxPt, current: pxPt)

        case .ellipse:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            activeDrag = .shape(kind: .ellipse, anchor: pxPt, start: pxPt, current: pxPt)

        case .counter:
            guard let doc = document else { return }
            let before = doc.snapshot
            let id = UUID()
            let radius = max(13, strokeWidthPt * 3.8) * scale
            let ann = Annotation.counter(
                id: id,
                center: pxPt,
                number: doc.nextCounterNumber,
                color: strokeColor,
                radiusPx: radius
            )
            document?.annotations.append(ann)
            selectedAnnotationID = id
            onSelectionChanged?(id)
            commitSnapshotChange(from: before, actionName: "Add Step Counter")

        case .pixelate, .blur, .spotlight, .redact, .redactOutside:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            activeDrag = .rectTool(tool: activeTool, start: pxPt, current: pxPt)

        case .magnifier:
            selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
            activeDrag = .magnifier(center: pxPt, radius: 52 * scale)
            updateLivePreview()

        case .text:
            // In Text mode, only interact with existing Text annotations (click to move, double-click to edit).
            // Clicking over a spotlight/redaction/shape places a brand-new Text box cleanly on top!
            if let hit = hitTestTopAnnotation(atPx: pxPt),
               case .text(let tid, let origin, let existingStr, let color, let fontSizePx, _) = hit,
               let before = document?.snapshot
            {
                if event.clickCount == 2 {
                    beginReeditingText(id: tid, original: hit, originPx: origin, text: existingStr, color: color, fontSizePx: fontSizePx)
                    return
                }
                selectedAnnotationID = hit.id
                onSelectionChanged?(hit.id)
                updateSelectionChrome()
                dragBaseComposite = nil
                dragPreviewAnnotation = nil
                activeDrag = .moveAnnotation(id: hit.id, original: hit, startPx: pxPt, beforeSnapshot: before, moved: false)
            } else {
                selectedAnnotationID = nil; onSelectionChanged?(nil); updateSelectionChrome()
                beginTextEditing(atViewPoint: viewPt, snipPixelOrigin: pxPt)
            }

        case .select, .crop, .cutOutHorizontal, .cutOutVertical, .liveText, .eyedropper:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        lastHoveredViewPoint = viewPt
        let pxPt = viewPointToSnipPixel(viewPt)

        switch activeDrag {
        case .none:
            break

        case .pen(var pts):
            if let last = pts.last, hypot(pxPt.x - last.x, pxPt.y - last.y) >= 1.5 {
                pts.append(pxPt)
                activeDrag = .pen(points: pts)
                updateLivePreview()
            }

        case .highlighter(var pts, let start, let blend):
            if event.modifierFlags.contains(.option) {
                if let last = pts.last, hypot(pxPt.x - last.x, pxPt.y - last.y) >= 2.0 {
                    pts.append(pxPt)
                }
            } else {
                let end = event.modifierFlags.contains(.shift)
                    ? constrainAngle45(from: start, to: pxPt)
                    : CGPoint(x: pxPt.x, y: abs(pxPt.y - start.y) < 12 * scaleFactor ? start.y : pxPt.y)
                pts = [start, end]
            }
            activeDrag = .highlighter(points: pts, start: start, blend: blend)
            updateLivePreview()

        case .shape(let kind, let anchor, _, _):
            // Always mirror / constrain from the immutable initial anchor so Option-drag never runs away.
            let adjusted = adjustShapeEndpoints(kind: kind, anchor: anchor, current: pxPt, modifiers: event.modifierFlags)
            activeDrag = .shape(kind: kind, anchor: anchor, start: adjusted.start, current: adjusted.end)
            updateLivePreview()

        case .rectTool(let tool, let start, _):
            activeDrag = .rectTool(tool: tool, start: start, current: pxPt)
            updateLivePreview()

        case .magnifier(let center, _):
            let r = max(24 * scaleFactor, hypot(pxPt.x - center.x, pxPt.y - center.y))
            activeDrag = .magnifier(center: center, radius: r)
            updateLivePreview()

        case .cutOut(let isH, let startPx, _):
            activeDrag = .cutOut(isHorizontal: isH, startPx: startPx, currentPx: pxPt)
            updateLivePreview()

        case .eraser(let lastPx, var erasedAny, let before):
            if eraseAnnotationsIntersecting(from: lastPx, to: pxPt) {
                erasedAny = true
            }
            activeDrag = .eraser(lastPx: pxPt, erasedAny: erasedAny, beforeSnapshot: before)

        case .moveAnnotation(let id, let original, let startPx, let before, _):
            let delta = CGPoint(x: pxPt.x - startPx.x, y: pxPt.y - startPx.y)
            let hasMoved = hypot(delta.x, delta.y) > 1.5
            let updated = original.translated(by: delta)
            if hasMoved {
                prepareDragBaseCompositeIfNeeded(hidingID: id)
                dragPreviewAnnotation = updated
                if let idx = document?.annotations.firstIndex(where: { $0.id == id }) {
                    document?.annotations[idx] = updated
                }
                updateDragTransformPreview(for: updated)
            }
            activeDrag = .moveAnnotation(id: id, original: original, startPx: startPx, beforeSnapshot: before, moved: hasMoved)

        case .resizeHandle(let id, let handle, let original, let before, _):
            let updated = original.updatingHandle(handle, to: pxPt)
            prepareDragBaseCompositeIfNeeded(hidingID: id)
            dragPreviewAnnotation = updated
            if let idx = document?.annotations.firstIndex(where: { $0.id == id }) {
                document?.annotations[idx] = updated
            }
            updateDragTransformPreview(for: updated)
            activeDrag = .resizeHandle(id: id, handle: handle, original: original, beforeSnapshot: before, resized: true)

        case .cropMove(let startPx, let initialRect):
            var moved = initialRect.offsetBy(dx: pxPt.x - startPx.x, dy: pxPt.y - startPx.y)
            moved.origin.x = max(cropStagePx.minX, min(cropStagePx.maxX - moved.width, moved.minX))
            moved.origin.y = max(cropStagePx.minY, min(cropStagePx.maxY - moved.height, moved.minY))
            pendingCropRectPx = moved
            updateCropOverlay()

        case .cropResize(let handle, let initialRect):
            let r = CropGeometry.resized(initialRect, handle: handle, to: pxPt, aspect: cropAspectRatio, within: cropStagePx)
            if r.width >= 8, r.height >= 8 {
                pendingCropRectPx = r
                updateCropOverlay()
            }

        case .cropNew(let startPx):
            let r = CropGeometry.drawn(from: startPx, to: pxPt, aspect: cropAspectRatio, within: cropStagePx)
            if r.width >= 4, r.height >= 4 {
                pendingCropRectPx = r
                updateCropOverlay()
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        NSEvent.isMouseCoalescingEnabled = true
        let finished = activeDrag
        activeDrag = .none
        dragBaseComposite = nil
        dragPreviewAnnotation = nil
        clearLivePreview()

        guard let doc = document else { return }
        // Capture scale into a local BEFORE mutating `document?.annotations` to prevent Swift exclusivity traps!
        let scale = max(1.0, doc.scaleFactor)

        switch finished {
        case .none, .cropMove, .cropResize, .cropNew:
            break

        case .pen(let pts):
            let simplified = StrokeGeometry.simplifyRDP(pts, epsilon: 0.75 * scale)
            guard !simplified.isEmpty else { return }
            let before = doc.snapshot
            let ann = Annotation.pen(id: UUID(), points: simplified, color: strokeColor, lineWidthPx: strokeWidthPt * scale)
            document?.annotations.append(ann)
            commitSnapshotChange(from: before, actionName: "Pen Stroke")

        case .highlighter(let pts, _, let blend):
            let simplified = StrokeGeometry.simplifyRDP(pts, epsilon: 1.0 * scale)
            guard simplified.count >= 2 else { return }
            let before = doc.snapshot
            let ann = Annotation.highlighter(
                id: UUID(),
                points: simplified,
                color: highlighterColor,
                lineWidthPx: highlighterWidthPt * scale,
                blendMode: blend
            )
            document?.annotations.append(ann)
            commitSnapshotChange(from: before, actionName: "Highlighter")

        case .shape(let kind, _, let start, let current):
            if hypot(current.x - start.x, current.y - start.y) < 3 * scale {
                if let hit = hitTestTopAnnotation(atPx: start) {
                    selectedAnnotationID = hit.id
                    onSelectionChanged?(hit.id)
                    updateSelectionChrome()
                }
                return
            }
            let before = doc.snapshot
            let id = UUID()
            let ann = Annotation.shape(
                id: id,
                kind: kind,
                start: start,
                end: current,
                color: strokeColor,
                lineWidthPx: strokeWidthPt * scale,
                fill: kind == .rectangle || kind == .ellipse ? shapeFill : nil
            )
            document?.annotations.append(ann)
            selectedAnnotationID = id
            onSelectionChanged?(id)
            commitSnapshotChange(from: before, actionName: "Add \(kind.rawValue.capitalized)")

        case .rectTool(let tool, let start, let current):
            let rect = CGRect(x: min(start.x, current.x), y: min(start.y, current.y), width: abs(current.x - start.x), height: abs(current.y - start.y))
            if rect.width < 4 || rect.height < 4 {
                if let hit = hitTestTopAnnotation(atPx: start) {
                    selectedAnnotationID = hit.id
                    onSelectionChanged?(hit.id)
                    updateSelectionChrome()
                }
                return
            }
            let before = doc.snapshot
            let id = UUID()
            switch tool {
            case .pixelate:
                let adaptiveBlock = max(12 * scale, min(min(rect.width, rect.height) * 0.16, 48 * scale), strokeWidthPt * 3.5 * scale)
                let ann = Annotation.pixelate(id: id, rect: rect, blockSizePx: adaptiveBlock)
                document?.annotations.append(ann)
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Pixelate")
            case .blur:
                let radius = max(10 * scale, min(min(rect.width, rect.height) * 0.14, 32 * scale), strokeWidthPt * 2.4 * scale)
                document?.annotations.append(.blur(id: id, rect: rect, radiusPx: radius))
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Blur")
            case .redactOutside:
                document?.annotations.append(.redactOutside(id: id, rect: rect, color: .black))
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Redact Outside")
            case .spotlight:
                let ann = Annotation.spotlight(id: id, rect: rect)
                document?.annotations.append(ann)
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Spotlight")
            default:
                let ann = Annotation.redact(id: id, rect: rect, color: .black)
                document?.annotations.append(ann)
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Redact")
            }

        case .magnifier(let center, let radius):
            let before = doc.snapshot
            let id = UUID()
            let ann = Annotation.magnifier(id: id, center: center, radiusPx: radius, zoom: 2.0)
            document?.annotations.append(ann)
            selectedAnnotationID = id
            onSelectionChanged?(id)
            commitSnapshotChange(from: before, actionName: "Add Magnifier")

        case .cutOut(let isHorizontal, let startPx, let currentPx):
            guard let flattenedContent = DocumentRenderer.renderContent(doc) else { return }
            let cropOrigin = doc.contentRect.origin
            let cutResult: CGImage?
            if isHorizontal {
                let y0 = Int((min(startPx.y, currentPx.y) - cropOrigin.y).rounded())
                let y1 = Int((max(startPx.y, currentPx.y) - cropOrigin.y).rounded())
                guard y1 - y0 >= 4 else { return }
                cutResult = ImageTransforms.cutOutHorizontalStrip(from: flattenedContent, minY: y0, maxY: y1)
            } else {
                let x0 = Int((min(startPx.x, currentPx.x) - cropOrigin.x).rounded())
                let x1 = Int((max(startPx.x, currentPx.x) - cropOrigin.x).rounded())
                guard x1 - x0 >= 4 else { return }
                cutResult = ImageTransforms.cutOutVerticalStrip(from: flattenedContent, minX: x0, maxX: x1)
            }
            if let cutResult {
                replaceWholeDocument(with: cutResult, actionName: "Cut Out Strip")
                onShortcutToolSelected?(.select)
            }

        case .eraser(_, let erasedAny, let before):
            if erasedAny {
                commitSnapshotChange(from: before, actionName: "Erase")
            }

        case .moveAnnotation(let id, _, _, let before, let moved):
            if moved {
                growCanvasToFitImage(id)
                commitSnapshotChange(from: before, actionName: "Move Annotation")
            } else {
                rerenderComposite(isUserEdit: false)
            }

        case .resizeHandle(let id, _, _, let before, let resized):
            if resized {
                growCanvasToFitImage(id)
                commitSnapshotChange(from: before, actionName: "Resize Annotation")
            } else {
                rerenderComposite(isUserEdit: false)
            }
        }
    }

    // MARK: - In-Place Text Editing

    private func beginTextEditing(
        atViewPoint viewPt: CGPoint,
        snipPixelOrigin pxPt: CGPoint,
        initialText: String = "",
        textColor: SRGBColor? = nil,
        fontSizePt: CGFloat? = nil
    ) {
        commitActiveTextIfNeeded()

        let effectiveFontPt = fontSizePt ?? textFontSizePt
        let effectiveColor = textColor ?? strokeColor
        // Align NSTextView's first glyph directly onto `viewPt` (zero lineFragmentPadding + matching origin offset)
        // so committed text never jumps on commit.
        let insetX: CGFloat = 6
        let insetY: CGFloat = 4
        let tv = NSTextView(frame: NSRect(
            x: viewPt.x - insetX,
            y: viewPt.y - insetY,
            width: 220,
            height: max(30, effectiveFontPt * 1.6 + insetY * 2)
        ))
        tv.isRichText = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.drawsBackground = true
        tv.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.85)
        tv.textColor = NSColor(cgColor: effectiveColor.cgColor) ?? .white
        tv.insertionPointColor = .white
        tv.font = NSFont.systemFont(ofSize: effectiveFontPt, weight: .semibold)
        tv.textContainerInset = NSSize(width: insetX, height: insetY)
        tv.textContainer?.lineFragmentPadding = 0
        tv.wantsLayer = true
        tv.layer?.cornerRadius = 5
        tv.layer?.borderColor = NSColor.controlAccentColor.cgColor
        tv.layer?.borderWidth = 1.5
        tv.string = initialText
        tv.delegate = self

        addSubview(tv)
        window?.makeFirstResponder(tv)
        activeTextView = tv
        activeTextOriginPx = pxPt
        if !initialText.isEmpty {
            textDidChange(Notification(name: NSText.didChangeNotification, object: tv))
            tv.selectAll(nil)
        }
    }

    private func beginReeditingText(
        id: UUID,
        original: Annotation,
        originPx: CGPoint,
        text: String,
        color: SRGBColor,
        fontSizePx: CGFloat
    ) {
        let scale = scaleFactor
        editingExistingTextID = id
        editingExistingTextOriginal = original
        // Temporarily hide the original annotation while editing in place.
        document?.annotations.removeAll { $0.id == id }
        selectedAnnotationID = nil
        onSelectionChanged?(nil)
        rerenderComposite(isUserEdit: false)

        let viewOrigin = snipPixelToViewPoint(originPx)
        beginTextEditing(
            atViewPoint: viewOrigin,
            snipPixelOrigin: originPx,
            initialText: text,
            textColor: color,
            fontSizePt: max(10, fontSizePx / scale)
        )
    }

    func commitActiveTextIfNeeded() {
        guard let tv = activeTextView, let originPx = activeTextOriginPx else { return }
        let text = tv.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let fontPt = tv.font?.pointSize ?? textFontSizePt
        let editID = editingExistingTextID
        let editOriginal = editingExistingTextOriginal

        tv.removeFromSuperview()
        activeTextView = nil
        activeTextOriginPx = nil
        editingExistingTextID = nil
        editingExistingTextOriginal = nil
        window?.makeFirstResponder(self)

        guard let doc = document else { return }
        let scale = max(1.0, doc.scaleFactor)

        if let editOriginal, let editID {
            // Re-editing an existing annotation: reconstruct `before` snapshot with the original text intact.
            var beforeDoc = doc
            beforeDoc.annotations.append(editOriginal)
            let before = beforeDoc.snapshot
            if !text.isEmpty {
                var color = strokeColor
                var background = textBackground
                if case .text(_, _, _, let c, _, let bg) = editOriginal {
                    color = c
                    background = bg
                }
                let updated = Annotation.text(
                    id: editID,
                    origin: originPx,
                    text: text,
                    color: color,
                    fontSizePx: fontPt * scale,
                    background: background
                )
                document?.annotations.append(updated)
                selectedAnnotationID = editID
                onSelectionChanged?(editID)
                commitSnapshotChange(from: before, actionName: "Edit Text")
            } else {
                // Emptying text deletes the annotation cleanly (with Undo).
                commitSnapshotChange(from: before, actionName: "Delete Text")
            }
            return
        }

        guard !text.isEmpty else { return }
        let before = doc.snapshot
        let id = UUID()
        let ann = Annotation.text(
            id: id,
            origin: originPx,
            text: text,
            color: strokeColor,
            fontSizePx: fontPt * scale,
            background: textBackground
        )
        document?.annotations.append(ann)
        selectedAnnotationID = id
        onSelectionChanged?(id)
        commitSnapshotChange(from: before, actionName: "Add Text")
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            let restoreOriginal = editingExistingTextOriginal
            textView.removeFromSuperview()
            activeTextView = nil
            activeTextOriginPx = nil
            editingExistingTextID = nil
            editingExistingTextOriginal = nil
            if let restoreOriginal {
                document?.annotations.append(restoreOriginal)
                selectedAnnotationID = restoreOriginal.id
                onSelectionChanged?(restoreOriginal.id)
                rerenderComposite(isUserEdit: false)
            }
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            // Return or Cmd+Return commits cleanly; Shift+Return or Option+Return inserts a newline.
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            commitActiveTextIfNeeded()
            return true
        }
        return false
    }

    func textDidChange(_ notification: Notification) {
        guard let tv = activeTextView else { return }
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let used = tv.layoutManager?.usedRect(for: tv.textContainer!) ?? NSRect(x: 0, y: 0, width: 200, height: 30)
        let newW = max(160, min(max(160, bounds.width - tv.frame.minX - 10), used.width + 28))
        let newH = max(30, used.height + 14)
        tv.frame.size = NSSize(width: newW, height: newH)
    }

    // MARK: - Live Preview & 120fps Drag Compositing

    private func prepareDragBaseCompositeIfNeeded(hidingID id: UUID) {
        guard dragBaseComposite == nil, var tempDoc = document else { return }
        tempDoc.annotations.removeAll { $0.id == id }
        if activeTool == .crop {
            tempDoc.cropRect = SnipPixelRect(cropStagePx)
            tempDoc.backdrop = .none
        }
        if let base = DocumentRenderer.render(tempDoc) {
            dragBaseComposite = base
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            compositeLayer.contents = base
            CATransaction.commit()
        }
    }

    private func updateDragTransformPreview(for ann: Annotation) {
        let scale = scaleFactor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveLayer.compositingFilter = nil
        liveFillLayer.path = nil
        liveLayer.lineDashPattern = nil

        switch ann {
        case .pen(_, let pts, let color, let w):
            liveLayer.fillColor = NSColor.clear.cgColor
            liveLayer.strokeColor = color.cgColor
            liveLayer.lineWidth = w / scale
            liveLayer.path = StrokeGeometry.smoothedMidpointPath(for: pts.map { snipPixelToViewPoint($0) })

        case .highlighter(_, let pts, let color, let w, let blend):
            liveLayer.fillColor = NSColor.clear.cgColor
            liveLayer.lineWidth = w / scale
            switch blend {
            case .multiplyOnLight:
                liveLayer.strokeColor = color.cgColor
                liveLayer.compositingFilter = CIFilter(name: "CIMultiplyBlendMode")
            case .screenOnDark:
                liveLayer.strokeColor = color.scaledRGB(by: 0.38).cgColor
                liveLayer.compositingFilter = CIFilter(name: "CIScreenBlendMode")
            }
            liveLayer.path = StrokeGeometry.smoothedMidpointPath(for: pts.map { snipPixelToViewPoint($0) })

        case .shape(_, let kind, let startPx, let endPx, let color, let w, let fill):
            drawLiveShape(kind: kind, startPx: startPx, endPx: endPx, color: color, widthPt: w / scale, fill: fill)

        case .image(_, let rect, let image):
            liveLayer.path = nil
            liveImageLayer.contents = image.cgImage
            liveImageLayer.frame = snipPixelRectToViewRect(rect.standardized)
            liveImageLayer.isHidden = false

        case .redactOutside(_, let rect, _):
            drawLiveRedactOutside(snipPixelRectToViewRect(rect.standardized))

        case .redact(_, let rect, let color):
            let vr = snipPixelRectToViewRect(rect.standardized)
            liveLayer.fillColor = color.cgColor
            liveLayer.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
            liveLayer.lineWidth = 1.0
            liveLayer.path = CGPath(rect: vr, transform: nil)

        case .pixelate(_, let rect, _), .blur(_, let rect, _):
            let vr = snipPixelRectToViewRect(rect.standardized)
            liveLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.24).cgColor
            liveLayer.strokeColor = NSColor.controlAccentColor.cgColor
            liveLayer.lineWidth = 1.5
            liveLayer.lineDashPattern = [4, 3]
            liveLayer.path = CGPath(rect: vr, transform: nil)

        case .spotlight(_, let rect):
            let vr = snipPixelRectToViewRect(rect.standardized)
            liveLayer.fillColor = NSColor.white.withAlphaComponent(0.16).cgColor
            liveLayer.strokeColor = NSColor.white.cgColor
            liveLayer.lineWidth = 1.5
            liveLayer.lineDashPattern = [5, 3]
            liveLayer.path = CGPath(rect: vr, transform: nil)

        case .counter(_, let center, _, let color, let radiusPx):
            let c = snipPixelToViewPoint(center)
            let r = radiusPx / scale
            liveLayer.fillColor = color.cgColor
            liveLayer.strokeColor = NSColor.white.cgColor
            liveLayer.lineWidth = 2.0
            liveLayer.path = CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2), transform: nil)

        case .magnifier(_, let center, let radiusPx, _):
            let c = snipPixelToViewPoint(center)
            let r = radiusPx / scale
            liveLayer.fillColor = NSColor.white.withAlphaComponent(0.18).cgColor
            liveLayer.strokeColor = NSColor.white.cgColor
            liveLayer.lineWidth = 2.5
            liveLayer.path = CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2), transform: nil)

        case .text:
            let vr = snipPixelRectToViewRect(ann.bounds(scaleFactor: scaleFactor))
            liveLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
            liveLayer.strokeColor = NSColor.controlAccentColor.cgColor
            liveLayer.lineWidth = 1.5
            liveLayer.path = CGPath(roundedRect: vr, cornerWidth: 4, cornerHeight: 4, transform: nil)
        }

        let viewBox = snipPixelRectToViewRect(ann.bounds(scaleFactor: scaleFactor))
        selectionLayer.path = CGPath(rect: viewBox, transform: nil)
        let hPath = CGMutablePath()
        for (_, ptPx) in ann.handles {
            let vp = snipPixelToViewPoint(ptPx)
            hPath.addEllipse(in: CGRect(x: vp.x - 4.5, y: vp.y - 4.5, width: 9, height: 9))
        }
        handleLayer.path = hPath
        CATransaction.commit()
    }

    private func drawLiveRedactOutside(_ keep: CGRect) {
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addRect(keep)
        liveFillLayer.fillRule = .evenOdd
        liveFillLayer.fillColor = NSColor.black.withAlphaComponent(0.72).cgColor
        liveFillLayer.path = path
        liveLayer.compositingFilter = nil
        liveLayer.fillColor = NSColor.clear.cgColor
        liveLayer.strokeColor = NSColor.white.cgColor
        liveLayer.lineWidth = 1.5
        liveLayer.lineDashPattern = [5, 3]
        liveLayer.path = CGPath(rect: keep, transform: nil)
    }

    private func drawLiveShape(
        kind: ShapeKind,
        startPx: CGPoint,
        endPx: CGPoint,
        color: SRGBColor,
        widthPt: CGFloat,
        fill: SRGBColor?
    ) {
        let s = snipPixelToViewPoint(startPx)
        let e = snipPixelToViewPoint(endPx)
        let scale = scaleFactor
        liveLayer.compositingFilter = nil
        liveLayer.lineDashPattern = nil
        liveLayer.lineWidth = widthPt
        liveLayer.strokeColor = color.cgColor
        liveLayer.fillColor = (kind == .rectangle || kind == .ellipse) ? (fill?.cgColor ?? NSColor.clear.cgColor) : NSColor.clear.cgColor
        liveFillLayer.path = nil

        let path = CGMutablePath()
        switch kind {
        case .line:
            path.move(to: s); path.addLine(to: e)
        case .arrow:
            if let head = StrokeGeometry.arrowHead(start: startPx, end: endPx, lineWidthPx: widthPt * scale, scaleFactor: scale) {
                path.move(to: s)
                path.addLine(to: snipPixelToViewPoint(head.shaftEnd))

                let headPath = CGMutablePath()
                headPath.move(to: e)
                headPath.addLine(to: snipPixelToViewPoint(head.left))
                headPath.addLine(to: snipPixelToViewPoint(head.right))
                headPath.closeSubpath()
                liveFillLayer.fillColor = color.cgColor
                liveFillLayer.path = headPath
            }
        case .rectangle:
            path.addRect(CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y)))
        case .ellipse:
            path.addEllipse(in: CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y)))
        }
        liveLayer.path = path
    }

    private func updateLivePreview() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveFillLayer.path = nil

        switch activeDrag {
        case .pen(let pts):
            let viewPts = pts.map { snipPixelToViewPoint($0) }
            liveLayer.compositingFilter = nil
            liveLayer.fillColor = NSColor.clear.cgColor
            liveLayer.strokeColor = strokeColor.cgColor
            liveLayer.lineWidth = strokeWidthPt
            liveLayer.lineDashPattern = nil
            liveLayer.path = StrokeGeometry.smoothedMidpointPath(for: viewPts)

        case .highlighter(let pts, _, let blend):
            let viewPts = pts.map { snipPixelToViewPoint($0) }
            liveLayer.fillColor = NSColor.clear.cgColor
            liveLayer.lineWidth = highlighterWidthPt
            liveLayer.lineDashPattern = nil
            switch blend {
            case .multiplyOnLight:
                liveLayer.strokeColor = highlighterColor.cgColor
                liveLayer.compositingFilter = CIFilter(name: "CIMultiplyBlendMode")
            case .screenOnDark:
                liveLayer.strokeColor = highlighterColor.scaledRGB(by: 0.38).cgColor
                liveLayer.compositingFilter = CIFilter(name: "CIScreenBlendMode")
            }
            liveLayer.path = StrokeGeometry.smoothedMidpointPath(for: viewPts)

        case .shape(let kind, _, let startPx, let endPx):
            drawLiveShape(kind: kind, startPx: startPx, endPx: endPx, color: strokeColor, widthPt: strokeWidthPt, fill: shapeFill)

        case .rectTool(let tool, let startPx, let endPx):
            let s = snipPixelToViewPoint(startPx)
            let e = snipPixelToViewPoint(endPx)
            let r = CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y))
            liveLayer.compositingFilter = nil
            liveLayer.lineWidth = 1.5
            if tool == .redactOutside {
                drawLiveRedactOutside(r)
                break
            }
            switch tool {
            case .redact:
                liveLayer.fillColor = NSColor.black.cgColor
                liveLayer.strokeColor = NSColor.white.withAlphaComponent(0.6).cgColor
                liveLayer.lineDashPattern = nil
            case .pixelate, .blur:
                liveLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor
                liveLayer.strokeColor = NSColor.controlAccentColor.cgColor
                liveLayer.lineDashPattern = [4, 3]
            case .spotlight:
                liveLayer.fillColor = NSColor.white.withAlphaComponent(0.18).cgColor
                liveLayer.strokeColor = NSColor.white.cgColor
                liveLayer.lineDashPattern = [5, 3]
            default:
                break
            }
            liveLayer.path = CGPath(rect: r, transform: nil)

        case .magnifier(let centerPx, let radiusPx):
            let c = snipPixelToViewPoint(centerPx)
            let r = radiusPx / scaleFactor
            liveLayer.compositingFilter = nil
            liveLayer.fillColor = NSColor.white.withAlphaComponent(0.16).cgColor
            liveLayer.strokeColor = NSColor.white.cgColor
            liveLayer.lineWidth = 2.5
            liveLayer.lineDashPattern = nil
            liveLayer.path = CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2), transform: nil)

        case .cutOut(let isH, let startPx, let currentPx):
            let s = snipPixelToViewPoint(startPx)
            let e = snipPixelToViewPoint(currentPx)
            // Clip Cut Out highlight strictly to the inner screenshot content card (excluding backdrop padding).
            let padPt = backdropPadPx / scaleFactor
            let contentBounds = bounds.insetBy(dx: padPt, dy: padPt)
            let rawRect = isH
                ? CGRect(x: contentBounds.minX, y: min(s.y, e.y), width: contentBounds.width, height: abs(e.y - s.y))
                : CGRect(x: min(s.x, e.x), y: contentBounds.minY, width: abs(e.x - s.x), height: contentBounds.height)
            let r = rawRect.intersection(contentBounds)
            liveLayer.compositingFilter = nil
            liveLayer.fillColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor
            liveLayer.strokeColor = NSColor.systemRed.cgColor
            liveLayer.lineWidth = 1.5
            liveLayer.lineDashPattern = [6, 4]
            liveLayer.path = r.isNull ? nil : CGPath(rect: r, transform: nil)

        default:
            liveLayer.path = nil
        }

        CATransaction.commit()
    }

    private func clearLivePreview() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveLayer.path = nil
        liveFillLayer.path = nil
        liveFillLayer.fillRule = .nonZero
        liveImageLayer.isHidden = true
        liveImageLayer.contents = nil
        liveLayer.compositingFilter = nil
        liveLayer.lineDashPattern = nil
        CATransaction.commit()
    }

    private func updateSelectionChrome() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        guard activeTool != .crop,
              let selID = selectedAnnotationID,
              let ann = document?.annotations.first(where: { $0.id == selID })
        else {
            selectionLayer.path = nil
            handleLayer.path = nil
            CATransaction.commit()
            return
        }

        let viewBox = snipPixelRectToViewRect(ann.bounds(scaleFactor: scaleFactor))
        selectionLayer.path = CGPath(rect: viewBox, transform: nil)

        let hPath = CGMutablePath()
        for (_, ptPx) in ann.handles {
            let vp = snipPixelToViewPoint(ptPx)
            hPath.addEllipse(in: CGRect(x: vp.x - 4.5, y: vp.y - 4.5, width: 9, height: 9))
        }
        handleLayer.path = hPath
        CATransaction.commit()
    }

    // MARK: - Helpers

    private func eraseAnnotationsIntersecting(from a: CGPoint, to b: CGPoint) -> Bool {
        guard let doc = document else { return false }
        let radius = 8.0 * scaleFactor
        var removed = false
        var remaining: [Annotation] = []
        remaining.reserveCapacity(doc.annotations.count)
        for ann in doc.annotations {
            if !ann.isProtectedFromEraser && ann.intersectsSegment(from: a, to: b, radiusPx: radius, scaleFactor: scaleFactor) {
                removed = true
            } else {
                remaining.append(ann)
            }
        }
        if removed {
            document?.annotations = remaining
            rerenderComposite(isUserEdit: false)
        }
        return removed
    }

    /// Hit-tests strictly in reverse visual render order (topmost layer first, then most-recently created)
    /// so arrows/shapes/text drawn over spotlights or highlighters are always selected before the backdrop mask.
    private func hitTestTopAnnotation(atPx pt: CGPoint) -> Annotation? {
        guard let doc = document else { return nil }
        let tol = 8.0 * scaleFactor
        let ordered = doc.annotations.enumerated().sorted { lhs, rhs in
            let lo = lhs.element.renderLayerOrder
            let ro = rhs.element.renderLayerOrder
            if lo != ro { return lo > ro }
            return lhs.offset > rhs.offset
        }
        for (_, ann) in ordered {
            if ann.hitTest(point: pt, tolerancePx: tol, scaleFactor: scaleFactor) {
                return ann
            }
        }
        return nil
    }

    private func hitTestAnnotationHandle(atPx pt: CGPoint, annotation: Annotation) -> ResizeHandle? {
        let hitRadius = 10.0 * scaleFactor
        for (handle, hPt) in annotation.handles {
            if hypot(pt.x - hPt.x, pt.y - hPt.y) <= hitRadius {
                return handle
            }
        }
        return nil
    }

    private func constrainAngle45(from start: CGPoint, to current: CGPoint) -> CGPoint {
        let dx = current.x - start.x
        let dy = current.y - start.y
        let len = hypot(dx, dy)
        let angle = atan2(dy, dx)
        let snapped = (angle / (.pi / 4.0)).rounded() * (.pi / 4.0)
        return CGPoint(x: start.x + cos(snapped) * len, y: start.y + sin(snapped) * len)
    }

    private func adjustShapeEndpoints(
        kind: ShapeKind,
        anchor: CGPoint,
        current: CGPoint,
        modifiers: NSEvent.ModifierFlags
    ) -> (start: CGPoint, end: CGPoint) {
        var s = anchor
        var e = current
        if modifiers.contains(.shift) {
            switch kind {
            case .line, .arrow:
                e = constrainAngle45(from: anchor, to: e)
            case .rectangle, .ellipse:
                let dx = e.x - anchor.x
                let dy = e.y - anchor.y
                let side = max(abs(dx), abs(dy))
                e = CGPoint(x: anchor.x + (dx >= 0 ? side : -side), y: anchor.y + (dy >= 0 ? side : -side))
            }
        }
        if modifiers.contains(.option), (kind == .rectangle || kind == .ellipse) {
            let dx = e.x - anchor.x
            let dy = e.y - anchor.y
            s = CGPoint(x: anchor.x - dx, y: anchor.y - dy)
        }
        return (s, e)
    }

    private func sampleEyedropper(atViewPoint viewPt: CGPoint) {
        guard let img = renderedComposite else { return }
        let pxX = max(0, min(img.width - 1, Int(floor(viewPt.x * scaleFactor))))
        let pxY = max(0, min(img.height - 1, Int(floor(viewPt.y * scaleFactor))))
        guard let pixelImg = img.cropping(to: CGRect(x: pxX, y: pxY, width: 1, height: 1)),
              let bytes = ImageEncoder.rgba8Bytes(for: pixelImg),
              bytes.count >= 4
        else { return }

        // Un-premultiply RGBA8 so semi-transparent pixels report true straight sRGB HEX.
        let a = bytes[3]
        let r: UInt8
        let g: UInt8
        let b: UInt8
        if a == 0 {
            r = 0; g = 0; b = 0
        } else if a == 255 {
            r = bytes[0]; g = bytes[1]; b = bytes[2]
        } else {
            let invA = 255.0 / Double(a)
            r = UInt8(min(255, Int((Double(bytes[0]) * invA).rounded())))
            g = UInt8(min(255, Int((Double(bytes[1]) * invA).rounded())))
            b = UInt8(min(255, Int((Double(bytes[2]) * invA).rounded())))
        }
        let hex = String(format: "#%02X%02X%02X", r, g, b)
        let color = SRGBColor(r: Double(r) / 255.0, g: Double(g) / 255.0, b: Double(b) / 255.0)
        onEyedropperSampled?(color, hex)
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

/// Scrollable, zoomable container wrapping `EditorCanvasDocumentView` with Windows 11 calm canvas surface.
final class EditorCanvasScrollView: NSScrollView {
    let canvasView = EditorCanvasDocumentView(frame: .zero)
    var onZoomChanged: ((CGFloat) -> Void)?
    /// True until the user picks their own zoom, so the picture refits whenever its size changes.
    private(set) var isFitted = true
    private var magObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let clip = CenteredClipView()
        clip.drawsBackground = true
        clip.backgroundColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? NSColor(calibratedWhite: 0.125, alpha: 1.0) : NSColor(calibratedWhite: 0.945, alpha: 1.0)
        }
        contentView = clip

        documentView = canvasView
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        allowsMagnification = true
        minMagnification = 0.1
        maxMagnification = 8.0
        magnification = 1.0
        borderType = .noBorder

        magObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveMagnifyNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isFitted = false
                self.canvasView.updateMagnificationFiltering(magnification: self.magnification)
                self.onZoomChanged?(self.magnification)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    isolated deinit {
        if let magObserver {
            NotificationCenter.default.removeObserver(magObserver)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // Cmd + Scroll wheel zooms smoothly around the cursor proportional to scroll delta.
        if event.modifierFlags.contains(.command) {
            let delta = event.scrollingDeltaY
            if abs(delta) > 0.05 {
                let scaleStep = event.hasPreciseScrollingDeltas
                    ? exp(max(-0.25, min(0.25, delta * 0.008)))
                    : (delta > 0 ? 1.12 : 1.0 / 1.12)
                let target = max(minMagnification, min(maxMagnification, magnification * scaleStep))
                let docPt = canvasView.convert(event.locationInWindow, from: nil)
                setMagnification(target, centeredAt: docPt)
                isFitted = false
                canvasView.updateMagnificationFiltering(magnification: magnification)
                onZoomChanged?(magnification)
            }
            return
        }
        super.scrollWheel(with: event)
    }

    func zoomToFit() {
        let docSize = canvasView.frame.size
        guard docSize.width > 1, docSize.height > 1 else { return }
        let pad: CGFloat = 44
        let availW = max(1, bounds.width - pad * 2)
        let availH = max(1, bounds.height - pad * 2)
        let fit = min(1.0, min(availW / docSize.width, availH / docSize.height))
        setZoom(fit)
        isFitted = true
    }

    func setZoom(_ factor: CGFloat) {
        let clamped = max(minMagnification, min(maxMagnification, factor))
        isFitted = false
        magnification = clamped
        canvasView.updateMagnificationFiltering(magnification: clamped)
        onZoomChanged?(clamped)
    }
}
