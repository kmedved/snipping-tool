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
    case spotlight
    case magnifier
    case text
    case redact
    case crop
    case cutOutHorizontal
    case cutOutVertical
    case liveText
    case eyedropper

    var isShapeOrCallout: Bool {
        switch self {
        case .arrow, .line, .rectangle, .ellipse, .counter, .pixelate, .spotlight, .magnifier, .redact:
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
    private let selectionLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    private let cropScrimLayer = CAShapeLayer()
    private let cropBorderLayer = CAShapeLayer()

    private var activeTextView: NSTextView?
    private var activeTextOriginPx: CGPoint?
    private var liveTextOverlayView: ImageAnalysisOverlayView?
    private var lastHoveredViewPoint: CGPoint?

    private(set) var document: SnipDocument?
    private(set) var renderedComposite: CGImage?
    private(set) var selectedAnnotationID: UUID?

    var activeTool: EditorTool = .pen {
        didSet {
            commitActiveTextIfNeeded()
            if oldValue == .crop && activeTool != .crop {
                cancelCropSession()
            }
            if activeTool == .crop {
                beginCropSession()
            }
            if activeTool == .pen || activeTool == .highlighter || activeTool == .eraser || activeTool == .liveText || activeTool == .eyedropper || activeTool == .crop || activeTool == .cutOutHorizontal || activeTool == .cutOutVertical {
                selectedAnnotationID = nil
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
    var shapeFilled: Bool = false
    var textHasBackdrop: Bool = true

    private enum ActiveDrag {
        case none
        case pen(points: [CGPoint])
        case highlighter(points: [CGPoint], start: CGPoint, blend: HighlighterBlendMode)
        case shape(kind: ShapeKind, start: CGPoint, current: CGPoint)
        case rectTool(tool: EditorTool, start: CGPoint, current: CGPoint)
        case magnifier(center: CGPoint, radius: CGFloat)
        case cutOut(isHorizontal: Bool, startPx: CGPoint, currentPx: CGPoint)
        case eraser(lastPx: CGPoint, erasedAny: Bool, beforeSnapshot: DocumentSnapshot)
        case moveAnnotation(id: UUID, original: Annotation, startPx: CGPoint, beforeSnapshot: DocumentSnapshot, moved: Bool)
        case resizeHandle(id: UUID, handle: ResizeHandle, original: Annotation, beforeSnapshot: DocumentSnapshot)
        case cropMove(startPx: CGPoint, initialRect: CGRect)
        case cropResize(handle: ResizeHandle, initialRect: CGRect)
        case cropNew(startPx: CGPoint)
    }

    private var activeDrag: ActiveDrag = .none
    private(set) var pendingCropRectPx: CGRect?

    var onDocumentChanged: ((_ isUserEdit: Bool) -> Void)?
    var onSelectionChanged: ((UUID?) -> Void)?
    var onCropStateChanged: ((Bool) -> Void)?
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
        if activeTool == .crop { return .zero }
        return document?.cropRect?.rect.origin ?? .zero
    }

    private var backdropPadPx: CGFloat {
        guard let doc = document, activeTool != .crop, doc.backdrop != .none else { return 0 }
        return DocumentRenderer.backdropPaddingPx(forContentSize: doc.contentPixelSize, scaleFactor: doc.scaleFactor)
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
        cancelCropSession()
        selectedAnnotationID = nil
        document = doc
        clearLiveTextAnalysis()
        rerenderComposite(isUserEdit: false)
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
            renderDoc.cropRect = nil
            renderDoc.backdrop = .none
        }

        guard let rendered = DocumentRenderer.render(renderDoc) else { return }
        renderedComposite = rendered

        let logicalSize = NSSize(
            width: CGFloat(rendered.width) / scaleFactor,
            height: CGFloat(rendered.height) / scaleFactor
        )
        frame = NSRect(origin: .zero, size: logicalSize)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        checkerLayer.frame = bounds
        compositeLayer.frame = bounds
        compositeLayer.contents = rendered
        compositeLayer.contentsScale = scaleFactor
        liveLayer.frame = bounds
        selectionLayer.frame = bounds
        handleLayer.frame = bounds
        cropScrimLayer.frame = bounds
        cropBorderLayer.frame = bounds
        CATransaction.commit()

        liveTextOverlayView?.frame = bounds
        updateSelectionChrome()
        updateCropOverlay()
        onDocumentChanged?(isUserEdit)
    }

    // MARK: - Undo / Redo & Whole-Image Mutations

    private func commitSnapshotChange(from before: DocumentSnapshot, actionName: String) {
        guard let after = document?.snapshot, before != after else { return }
        registerSnapshotUndo(to: before, actionName: actionName)
        clearLiveTextAnalysis()
        rerenderComposite(isUserEdit: true)
    }

    private func registerSnapshotUndo(to targetSnapshot: DocumentSnapshot, actionName: String) {
        guard let um = window?.undoManager else { return }
        um.registerUndo(withTarget: self) { target in
            guard let current = target.document?.snapshot else { return }
            target.document?.snapshot = targetSnapshot
            target.selectedAnnotationID = nil
            target.registerSnapshotUndo(to: current, actionName: actionName)
            target.clearLiveTextAnalysis()
            target.rerenderComposite(isUserEdit: true)
        }
        um.setActionName(actionName)
    }

    /// Replaces the document's base image cleanly (used by Resize, Cut Out, and Add Capture/Composite)
    /// while preserving full Undo/Redo back to the exact prior `SnipDocument` state.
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
        registerFullDocumentUndo(to: previousDoc, actionName: actionName)
        document = updatedDoc
        selectedAnnotationID = nil
        clearLiveTextAnalysis()
        rerenderComposite(isUserEdit: true)
    }

    private func registerFullDocumentUndo(to previousDoc: SnipDocument, actionName: String) {
        guard let um = window?.undoManager else { return }
        um.registerUndo(withTarget: self) { target in
            guard let current = target.document else { return }
            target.document = previousDoc
            target.selectedAnnotationID = nil
            target.registerFullDocumentUndo(to: current, actionName: actionName)
            target.clearLiveTextAnalysis()
            target.rerenderComposite(isUserEdit: true)
        }
        um.setActionName(actionName)
    }

    func setBackdrop(_ preset: BackdropPreset) {
        guard let doc = document, doc.backdrop != preset else { return }
        let before = doc.snapshot
        document?.backdrop = preset
        commitSnapshotChange(from: before, actionName: "Backdrop")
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
        let kept = doc.annotations.filter { $0.isRedaction }
        guard kept.count != doc.annotations.count else { return }
        document?.annotations = kept
        selectedAnnotationID = nil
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
        let full = CGRect(x: 0, y: 0, width: doc.baseImage.width, height: doc.baseImage.height)
        pendingCropRectPx = doc.cropRect?.rect ?? full
        rerenderComposite(isUserEdit: false)
        onCropStateChanged?(true)
    }

    func applyCrop() {
        guard let doc = document, let cropPx = pendingCropRectPx else { return }
        let full = CGRect(x: 0, y: 0, width: doc.baseImage.width, height: doc.baseImage.height)
        let clamped = cropPx.standardized.integral.intersection(full)
        guard !clamped.isNull, clamped.width >= 4, clamped.height >= 4 else {
            cancelCropSession()
            return
        }
        let before = doc.snapshot
        pendingCropRectPx = nil
        cropScrimLayer.isHidden = true
        cropBorderLayer.isHidden = true
        document?.cropRect = (clamped == full) ? nil : SnipPixelRect(clamped)
        activeTool = .select
        onCropStateChanged?(false)
        commitSnapshotChange(from: before, actionName: "Crop")
    }

    func cancelCropSession() {
        let wasCropping = pendingCropRectPx != nil
        pendingCropRectPx = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cropScrimLayer.isHidden = true
        cropBorderLayer.isHidden = true
        CATransaction.commit()
        if wasCropping {
            rerenderComposite(isUserEdit: false)
            onCropStateChanged?(false)
        }
    }

    private func updateCropOverlay() {
        guard activeTool == .crop, let cropPx = pendingCropRectPx else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cropScrimLayer.isHidden = true
            cropBorderLayer.isHidden = true
            CATransaction.commit()
            return
        }

        let cropView = snipPixelRectToViewRect(cropPx)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cropScrimLayer.isHidden = false
        cropBorderLayer.isHidden = false

        let scrim = CGMutablePath()
        scrim.addRect(bounds)
        scrim.addRect(cropView)
        cropScrimLayer.path = scrim

        let border = CGMutablePath()
        border.addRect(cropView)
        let handleSize: CGFloat = 8
        let corners = [
            CGPoint(x: cropView.minX, y: cropView.minY),
            CGPoint(x: cropView.maxX, y: cropView.minY),
            CGPoint(x: cropView.minX, y: cropView.maxY),
            CGPoint(x: cropView.maxX, y: cropView.maxY),
        ]
        for c in corners {
            border.addRect(CGRect(x: c.x - handleSize * 0.5, y: c.y - handleSize * 0.5, width: handleSize, height: handleSize))
        }
        cropBorderLayer.path = border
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
        // Tab anywhere over canvas copies exact sRGB HEX pixel color under cursor (Shottr favorite!).
        if event.keyCode == 48 {
            if let pt = lastHoveredViewPoint {
                sampleEyedropper(atViewPoint: pt)
            }
            return
        }

        if activeTool == .crop {
            if event.keyCode == 36 || event.keyCode == 76 {
                applyCrop()
                return
            }
            if event.keyCode == 53 {
                cancelCropSession()
                onShortcutToolSelected?(.select)
                return
            }
        }

        if event.keyCode == 51 || event.keyCode == 117 {
            if selectedAnnotationID != nil {
                deleteSelectedAnnotation()
                return
            }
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
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if mods.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased() {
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
            case "s": mapped = .spotlight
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
            if let handle = hitTestCropHandle(atPx: pxPt, cropRect: cropPx) {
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
            activeDrag = .resizeHandle(id: selID, handle: handle, original: ann, beforeSnapshot: before)
            return
        }

        if activeTool == .select {
            if let hit = hitTestTopAnnotation(atPx: pxPt), let before = document?.snapshot {
                selectedAnnotationID = hit.id
                onSelectionChanged?(hit.id)
                updateSelectionChrome()
                activeDrag = .moveAnnotation(id: hit.id, original: hit, startPx: pxPt, beforeSnapshot: before, moved: false)
            } else {
                selectedAnnotationID = nil
                onSelectionChanged?(nil)
                updateSelectionChrome()
            }
            return
        }

        // Clicking an already-selected annotation drags it (except in Pen/Highlighter/Eraser/Counter)
        if let selID = selectedAnnotationID,
           let selAnn = document?.annotations.first(where: { $0.id == selID }),
           selAnn.hitTest(point: pxPt, tolerancePx: 8 * scaleFactor),
           let before = document?.snapshot,
           activeTool != .pen && activeTool != .highlighter && activeTool != .eraser && activeTool != .counter
        {
            activeDrag = .moveAnnotation(id: selID, original: selAnn, startPx: pxPt, beforeSnapshot: before, moved: false)
            return
        }

        switch activeTool {
        case .pen:
            selectedAnnotationID = nil; updateSelectionChrome()
            NSEvent.isMouseCoalescingEnabled = false
            activeDrag = .pen(points: [pxPt])
            updateLivePreview()

        case .highlighter:
            selectedAnnotationID = nil; updateSelectionChrome()
            NSEvent.isMouseCoalescingEnabled = false
            let sourceImg = renderedComposite ?? document!.baseImage
            let samplePt = CGPoint(x: viewPt.x * scaleFactor, y: viewPt.y * scaleFactor)
            let blend = StrokeGeometry.recommendHighlighterBlendMode(in: sourceImg, around: samplePt)
            activeDrag = .highlighter(points: [pxPt], start: pxPt, blend: blend)
            updateLivePreview()

        case .eraser:
            selectedAnnotationID = nil; updateSelectionChrome()
            guard let before = document?.snapshot else { return }
            let hit = eraseAnnotationsIntersecting(from: pxPt, to: pxPt)
            activeDrag = .eraser(lastPx: pxPt, erasedAny: hit, beforeSnapshot: before)

        case .arrow:
            selectedAnnotationID = nil; updateSelectionChrome()
            activeDrag = .shape(kind: .arrow, start: pxPt, current: pxPt)

        case .line:
            selectedAnnotationID = nil; updateSelectionChrome()
            activeDrag = .shape(kind: .line, start: pxPt, current: pxPt)

        case .rectangle:
            selectedAnnotationID = nil; updateSelectionChrome()
            activeDrag = .shape(kind: .rectangle, start: pxPt, current: pxPt)

        case .ellipse:
            selectedAnnotationID = nil; updateSelectionChrome()
            activeDrag = .shape(kind: .ellipse, start: pxPt, current: pxPt)

        case .counter:
            guard let doc = document else { return }
            let before = doc.snapshot
            let id = UUID()
            let radius = max(13, strokeWidthPt * 3.8) * scaleFactor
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

        case .pixelate, .spotlight, .redact:
            selectedAnnotationID = nil; updateSelectionChrome()
            activeDrag = .rectTool(tool: activeTool, start: pxPt, current: pxPt)

        case .magnifier:
            selectedAnnotationID = nil; updateSelectionChrome()
            activeDrag = .magnifier(center: pxPt, radius: 52 * scaleFactor)
            updateLivePreview()

        case .text:
            if let hit = hitTestTopAnnotation(atPx: pxPt), let before = document?.snapshot {
                selectedAnnotationID = hit.id
                onSelectionChanged?(hit.id)
                updateSelectionChrome()
                activeDrag = .moveAnnotation(id: hit.id, original: hit, startPx: pxPt, beforeSnapshot: before, moved: false)
            } else {
                selectedAnnotationID = nil; updateSelectionChrome()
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

        case .shape(let kind, let start, _):
            let adjusted = adjustShapeEndpoints(kind: kind, start: start, current: pxPt, modifiers: event.modifierFlags)
            activeDrag = .shape(kind: kind, start: adjusted.start, current: adjusted.end)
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
            if let idx = document?.annotations.firstIndex(where: { $0.id == id }) {
                document?.annotations[idx] = original.translated(by: delta)
                rerenderComposite(isUserEdit: false)
            }
            activeDrag = .moveAnnotation(id: id, original: original, startPx: startPx, beforeSnapshot: before, moved: hypot(delta.x, delta.y) > 1.5)

        case .resizeHandle(let id, let handle, let original, let before):
            if let idx = document?.annotations.firstIndex(where: { $0.id == id }) {
                document?.annotations[idx] = original.updatingHandle(handle, to: pxPt)
                rerenderComposite(isUserEdit: false)
            }
            activeDrag = .resizeHandle(id: id, handle: handle, original: original, beforeSnapshot: before)

        case .cropMove(let startPx, let initialRect):
            guard let doc = document else { return }
            let full = CGRect(x: 0, y: 0, width: doc.baseImage.width, height: doc.baseImage.height)
            var moved = initialRect.offsetBy(dx: pxPt.x - startPx.x, dy: pxPt.y - startPx.y)
            moved.origin.x = max(0, min(full.width - moved.width, moved.origin.x))
            moved.origin.y = max(0, min(full.height - moved.height, moved.origin.y))
            pendingCropRectPx = moved
            updateCropOverlay()

        case .cropResize(let handle, let initialRect):
            guard let doc = document else { return }
            let full = CGRect(x: 0, y: 0, width: doc.baseImage.width, height: doc.baseImage.height)
            let clampedPt = CGPoint(x: max(0, min(full.width, pxPt.x)), y: max(0, min(full.height, pxPt.y)))
            var minX = initialRect.minX, maxX = initialRect.maxX
            var minY = initialRect.minY, maxY = initialRect.maxY
            switch handle {
            case .topLeft: minX = clampedPt.x; minY = clampedPt.y
            case .topRight: maxX = clampedPt.x; minY = clampedPt.y
            case .bottomLeft: minX = clampedPt.x; maxY = clampedPt.y
            case .bottomRight: maxX = clampedPt.x; maxY = clampedPt.y
            case .start, .end: break
            }
            let r = CGRect(x: min(minX, maxX), y: min(minY, maxY), width: abs(maxX - minX), height: abs(maxY - minY))
            if r.width >= 8, r.height >= 8 {
                pendingCropRectPx = r
                updateCropOverlay()
            }

        case .cropNew(let startPx):
            guard let doc = document else { return }
            let full = CGRect(x: 0, y: 0, width: doc.baseImage.width, height: doc.baseImage.height)
            let clamped = CGPoint(x: max(0, min(full.width, pxPt.x)), y: max(0, min(full.height, pxPt.y)))
            let r = CGRect(x: min(startPx.x, clamped.x), y: min(startPx.y, clamped.y), width: abs(clamped.x - startPx.x), height: abs(clamped.y - startPx.y)).intersection(full)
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
        clearLivePreview()

        guard let doc = document else { return }

        switch finished {
        case .none, .cropMove, .cropResize, .cropNew:
            break

        case .pen(let pts):
            let simplified = StrokeGeometry.simplifyRDP(pts, epsilon: 0.75 * scaleFactor)
            guard !simplified.isEmpty else { return }
            let before = doc.snapshot
            document?.annotations.append(.pen(id: UUID(), points: simplified, color: strokeColor, lineWidthPx: strokeWidthPt * scaleFactor))
            commitSnapshotChange(from: before, actionName: "Pen Stroke")

        case .highlighter(let pts, _, let blend):
            let simplified = StrokeGeometry.simplifyRDP(pts, epsilon: 1.0 * scaleFactor)
            guard simplified.count >= 2 else { return }
            let before = doc.snapshot
            document?.annotations.append(.highlighter(id: UUID(), points: simplified, color: highlighterColor, lineWidthPx: highlighterWidthPt * scaleFactor, blendMode: blend))
            commitSnapshotChange(from: before, actionName: "Highlighter")

        case .shape(let kind, let start, let current):
            if hypot(current.x - start.x, current.y - start.y) < 3 * scaleFactor {
                if let hit = hitTestTopAnnotation(atPx: start) {
                    selectedAnnotationID = hit.id
                    onSelectionChanged?(hit.id)
                    updateSelectionChrome()
                }
                return
            }
            let before = doc.snapshot
            let id = UUID()
            document?.annotations.append(.shape(id: id, kind: kind, start: start, end: current, color: strokeColor, lineWidthPx: strokeWidthPt * scaleFactor, filled: shapeFilled))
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
                document?.annotations.append(.pixelate(id: id, rect: rect, blockSizePx: max(8, strokeWidthPt * 3.0) * scaleFactor))
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Pixelate")
            case .spotlight:
                document?.annotations.append(.spotlight(id: id, rect: rect))
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Spotlight")
            default:
                document?.annotations.append(.redact(id: id, rect: rect, color: .black))
                selectedAnnotationID = id; onSelectionChanged?(id)
                commitSnapshotChange(from: before, actionName: "Redact")
            }

        case .magnifier(let center, let radius):
            let before = doc.snapshot
            let id = UUID()
            document?.annotations.append(.magnifier(id: id, center: center, radiusPx: radius, zoom: 2.0))
            selectedAnnotationID = id
            onSelectionChanged?(id)
            commitSnapshotChange(from: before, actionName: "Add Magnifier")

        case .cutOut(let isHorizontal, let startPx, let currentPx):
            guard let flattenedContent = DocumentRenderer.renderContent(doc) else { return }
            let cropOrigin = doc.cropRect?.rect.origin ?? .zero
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

        case .moveAnnotation(_, _, _, let before, let moved):
            if moved {
                commitSnapshotChange(from: before, actionName: "Move Annotation")
            }

        case .resizeHandle(_, _, _, let before):
            commitSnapshotChange(from: before, actionName: "Resize Annotation")
        }
    }

    // MARK: - In-Place Text Editing

    private func beginTextEditing(atViewPoint viewPt: CGPoint, snipPixelOrigin pxPt: CGPoint) {
        commitActiveTextIfNeeded()

        let tv = NSTextView(frame: NSRect(x: viewPt.x, y: viewPt.y, width: 220, height: max(30, textFontSizePt * 1.6)))
        tv.isRichText = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.drawsBackground = true
        tv.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.85)
        tv.textColor = NSColor(cgColor: strokeColor.cgColor) ?? .white
        tv.insertionPointColor = .white
        tv.font = NSFont.systemFont(ofSize: textFontSizePt, weight: .semibold)
        tv.textContainerInset = NSSize(width: 4, height: 4)
        tv.wantsLayer = true
        tv.layer?.cornerRadius = 5
        tv.layer?.borderColor = NSColor.controlAccentColor.cgColor
        tv.layer?.borderWidth = 1.5
        tv.delegate = self

        addSubview(tv)
        window?.makeFirstResponder(tv)
        activeTextView = tv
        activeTextOriginPx = pxPt
    }

    func commitActiveTextIfNeeded() {
        guard let tv = activeTextView, let originPx = activeTextOriginPx else { return }
        let text = tv.string.trimmingCharacters(in: .whitespacesAndNewlines)
        tv.removeFromSuperview()
        activeTextView = nil
        activeTextOriginPx = nil

        guard !text.isEmpty, let doc = document else { return }
        let before = doc.snapshot
        let id = UUID()
        document?.annotations.append(.text(
            id: id,
            origin: originPx,
            text: text,
            color: strokeColor,
            fontSizePx: textFontSizePt * scaleFactor,
            hasBackdrop: textHasBackdrop
        ))
        selectedAnnotationID = id
        onSelectionChanged?(id)
        commitSnapshotChange(from: before, actionName: "Add Text")
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            textView.removeFromSuperview()
            activeTextView = nil
            activeTextOriginPx = nil
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)),
           let event = NSApp.currentEvent,
           event.modifierFlags.contains(.command)
        {
            commitActiveTextIfNeeded()
            return true
        }
        return false
    }

    func textDidChange(_ notification: Notification) {
        guard let tv = activeTextView else { return }
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let used = tv.layoutManager?.usedRect(for: tv.textContainer!) ?? NSRect(x: 0, y: 0, width: 200, height: 30)
        let newW = max(180, min(bounds.width - tv.frame.minX - 10, used.width + 32))
        let newH = max(30, used.height + 16)
        tv.frame.size = NSSize(width: newW, height: newH)
    }

    // MARK: - Live Preview & Selection Chrome

    private func updateLivePreview() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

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

        case .shape(let kind, let startPx, let endPx):
            let s = snipPixelToViewPoint(startPx)
            let e = snipPixelToViewPoint(endPx)
            liveLayer.compositingFilter = nil
            liveLayer.lineDashPattern = nil
            liveLayer.lineWidth = strokeWidthPt
            liveLayer.strokeColor = strokeColor.cgColor
            liveLayer.fillColor = (shapeFilled && (kind == .rectangle || kind == .ellipse)) ? strokeColor.cgColor : NSColor.clear.cgColor
            let path = CGMutablePath()
            switch kind {
            case .line:
                path.move(to: s); path.addLine(to: e)
            case .arrow:
                path.move(to: s); path.addLine(to: e)
                let angle = atan2(e.y - s.y, e.x - s.x)
                let len = hypot(e.x - s.x, e.y - s.y)
                let headLen = max(strokeWidthPt * 3.8, min(28, len * 0.35))
                let headAngle: CGFloat = .pi / 6.5
                path.move(to: e); path.addLine(to: CGPoint(x: e.x - headLen * cos(angle - headAngle), y: e.y - headLen * sin(angle - headAngle)))
                path.move(to: e); path.addLine(to: CGPoint(x: e.x - headLen * cos(angle + headAngle), y: e.y - headLen * sin(angle + headAngle)))
            case .rectangle:
                path.addRect(CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y)))
            case .ellipse:
                path.addEllipse(in: CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y)))
            }
            liveLayer.path = path

        case .rectTool(let tool, let startPx, let endPx):
            let s = snipPixelToViewPoint(startPx)
            let e = snipPixelToViewPoint(endPx)
            let r = CGRect(x: min(s.x, e.x), y: min(s.y, e.y), width: abs(e.x - s.x), height: abs(e.y - s.y))
            liveLayer.compositingFilter = nil
            liveLayer.lineWidth = 1.5
            switch tool {
            case .redact:
                liveLayer.fillColor = NSColor.black.cgColor
                liveLayer.strokeColor = NSColor.white.withAlphaComponent(0.6).cgColor
                liveLayer.lineDashPattern = nil
            case .pixelate:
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
            let r = isH
                ? CGRect(x: 0, y: min(s.y, e.y), width: bounds.width, height: abs(e.y - s.y))
                : CGRect(x: min(s.x, e.x), y: 0, width: abs(e.x - s.x), height: bounds.height)
            liveLayer.compositingFilter = nil
            liveLayer.fillColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor
            liveLayer.strokeColor = NSColor.systemRed.cgColor
            liveLayer.lineWidth = 1.5
            liveLayer.lineDashPattern = [6, 4]
            liveLayer.path = CGPath(rect: r, transform: nil)

        default:
            liveLayer.path = nil
        }

        CATransaction.commit()
    }

    private func clearLivePreview() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveLayer.path = nil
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

        let viewBox = snipPixelRectToViewRect(ann.boundingBox)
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
            if !ann.isRedaction && ann.intersectsSegment(from: a, to: b, radiusPx: radius) {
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

    private func hitTestTopAnnotation(atPx pt: CGPoint) -> Annotation? {
        guard let doc = document else { return nil }
        let tol = 8.0 * scaleFactor
        for ann in doc.annotations.reversed() {
            if ann.hitTest(point: pt, tolerancePx: tol) {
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

    private func hitTestCropHandle(atPx pt: CGPoint, cropRect: CGRect) -> ResizeHandle? {
        let r = 12.0 * scaleFactor
        let corners: [(ResizeHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: cropRect.minX, y: cropRect.minY)),
            (.topRight, CGPoint(x: cropRect.maxX, y: cropRect.minY)),
            (.bottomLeft, CGPoint(x: cropRect.minX, y: cropRect.maxY)),
            (.bottomRight, CGPoint(x: cropRect.maxX, y: cropRect.maxY)),
        ]
        for (handle, cp) in corners {
            if hypot(pt.x - cp.x, pt.y - cp.y) <= r {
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
        start: CGPoint,
        current: CGPoint,
        modifiers: NSEvent.ModifierFlags
    ) -> (start: CGPoint, end: CGPoint) {
        var s = start
        var e = current
        if modifiers.contains(.shift) {
            switch kind {
            case .line, .arrow:
                e = constrainAngle45(from: s, to: e)
            case .rectangle, .ellipse:
                let dx = e.x - s.x
                let dy = e.y - s.y
                let side = max(abs(dx), abs(dy))
                e = CGPoint(x: s.x + (dx >= 0 ? side : -side), y: s.y + (dy >= 0 ? side : -side))
            }
        }
        if modifiers.contains(.option), (kind == .rectangle || kind == .ellipse) {
            let dx = e.x - s.x
            let dy = e.y - s.y
            s = CGPoint(x: start.x - dx, y: start.y - dy)
        }
        return (s, e)
    }

    private func sampleEyedropper(atViewPoint viewPt: CGPoint) {
        guard let img = renderedComposite else { return }
        let pxX = max(0, min(img.width - 1, Int((viewPt.x * scaleFactor).rounded())))
        let pxY = max(0, min(img.height - 1, Int((viewPt.y * scaleFactor).rounded())))
        guard let pixelImg = img.cropping(to: CGRect(x: pxX, y: pxY, width: 1, height: 1)),
              let bytes = ImageEncoder.rgba8Bytes(for: pixelImg),
              bytes.count >= 4
        else { return }

        let r = bytes[0], g = bytes[1], b = bytes[2]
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
        // Cmd + Scroll wheel zooms smoothly (like Windows 11 Snipping Tool & Shottr).
        if event.modifierFlags.contains(.command) {
            let delta = event.scrollingDeltaY
            if abs(delta) > 0.1 {
                let factor = delta > 0 ? 1.08 : 0.92
                setZoom(magnification * factor)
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
    }

    func setZoom(_ factor: CGFloat) {
        let clamped = max(minMagnification, min(maxMagnification, factor))
        magnification = clamped
        canvasView.updateMagnificationFiltering(magnification: clamped)
        onZoomChanged?(clamped)
    }
}
