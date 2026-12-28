import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import SnipCore
import SwiftUI

/// Borderless non-activating panel used to present the frozen display frame over all Spaces
/// including full-screen apps.
final class OverlayPanel: NSPanel {
    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        hidesOnDeactivate = false
        // Non-opaque so a not-yet-drawn frame shows the live desktop instead of flashing black.
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        animationBehavior = .none
        isReleasedWhenClosed = false
        allowsToolTipsWhenApplicationIsInactive = true
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Never let AppKit clamp our full-display overlay below the menu bar or notch.
        frameRect
    }
}

/// What to do with a rectangle once it is taken. `.standard` follows the user's After Snip settings.
enum SnipAction {
    case standard, copy, save, edit, pin, text
}

struct OverlayRegion: Equatable, Codable {
    var displayID: UInt32
    var localRect: CGRect
}

struct OverlayOptions {
    var windowCaptureIsolatedDefault = false
    /// Release the mouse into an adjustable selection instead of capturing right away.
    var adjustByDefault = false
    var loupeAlwaysOn = false
    var guidesOn = false
    var lastRegion: OverlayRegion?
}

enum OverlaySelectionResult {
    case rectangle(display: DisplayGeometry, localRect: CGRect, action: SnipAction)
    case freeform(display: DisplayGeometry, localPoints: [CGPoint])
    case window(display: DisplayGeometry, candidate: WindowCandidate, requestIsolated: Bool)
    case fullScreen(display: DisplayGeometry)
    case scrolling(display: DisplayGeometry, localRect: CGRect)
    case ocrQR(display: DisplayGeometry, localRect: CGRect)
    case color(display: DisplayGeometry, hex: String)
}

/// Flipped display-local overlay view showing the frozen frame via `layer.contents` with a `CAShapeLayer`
/// even-odd dimming scrim. Built once per display and reused: `beginSession` / `show` / `endSession`.
final class OverlayCanvasView: NSView {
    let geometry: DisplayGeometry
    private var layout: DisplaySpaceLayout
    private var windowsFrontToBack: [WindowCandidate] = []
    private var hideScrimForAlignmentTest = false
    private var options = OverlayOptions()

    private let imageLayer = CALayer()
    private let scrimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    private let freeformLayer = CAShapeLayer()
    private let guideLayer = CAShapeLayer()
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let loupeContainer = NSView()
    private let loupeImageLayer = CALayer()
    private let loupeCrosshairLayer = CAShapeLayer()
    private let loupeInfoLabel = NSTextField(labelWithString: "")
    private var frozenImage: CGImage?
    private var pillHostingView: NSHostingView<OverlayModePillView>?
    private var adjustBar: NSHostingView<OverlayAdjustBarView>?
    private var trackingArea: NSTrackingArea?

    private var mode: CaptureMode = .rectangle
    private var showsPill = false
    private var dragOrigin: CGPoint?
    private var currentRect: CGRect?
    private var freeformPoints: [CGPoint] = []
    private var hoveredWindow: WindowHitResult?
    private var isSpaceRepositioning = false
    private var lastDragPoint: CGPoint = .zero
    private var lastHoverPoint: CGPoint?
    private var isDragging = false
    private var pressPoint: CGPoint = .zero
    /// Farthest the pointer got from where it was pressed. Up to `clickSlop` points it was a click, not a drag.
    private var dragTravel: CGFloat = 0
    private static let clickSlop: CGFloat = 3

    private enum AdjustDrag {
        case move(from: CGPoint, original: CGRect)
        case resize(RectHandle, original: CGRect)
    }

    private var startedFromAdjust = false

    /// Selection being fine-tuned before capture; `nil` when a release captures immediately.
    private var adjustedRect: CGRect?
    private var adjustDrag: AdjustDrag?

    var onSelect: ((OverlaySelectionResult) -> Void)?
    var onModeChangeRequested: ((CaptureMode) -> Void)?
    var onRecallLastRegion: (() -> Void)?
    var onToggleLoupe: (() -> Void)?
    var onToggleGuides: (() -> Void)?
    var onCancel: (() -> Void)?

    init(geometry: DisplayGeometry, pillState: OverlayModePillState) {
        self.geometry = geometry
        self.layout = DisplaySpaceLayout(primaryDisplayHeight: 0, displays: [])
        super.init(frame: CGRect(origin: .zero, size: geometry.appKitFrame.rect.size))

        wantsLayer = true
        let rootLayer = CALayer()
        rootLayer.isGeometryFlipped = true
        self.layer = rootLayer

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        imageLayer.frame = bounds
        imageLayer.contentsScale = geometry.scaleFactor
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .nearest
        imageLayer.minificationFilter = .nearest
        rootLayer.addSublayer(imageLayer)

        scrimLayer.frame = bounds
        scrimLayer.fillRule = .evenOdd
        rootLayer.addSublayer(scrimLayer)

        borderLayer.frame = bounds
        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.96).cgColor
        borderLayer.lineWidth = 1.5
        rootLayer.addSublayer(borderLayer)

        freeformLayer.frame = bounds
        freeformLayer.fillColor = NSColor.clear.cgColor
        freeformLayer.strokeColor = NSColor.white.cgColor
        freeformLayer.lineWidth = 2.0
        freeformLayer.lineCap = .round
        freeformLayer.lineJoin = .round
        rootLayer.addSublayer(freeformLayer)

        guideLayer.frame = bounds
        guideLayer.fillColor = NSColor.clear.cgColor
        guideLayer.strokeColor = NSColor.white.withAlphaComponent(0.72).cgColor
        guideLayer.lineWidth = 1
        guideLayer.shadowColor = NSColor.black.cgColor
        guideLayer.shadowOpacity = 0.6
        guideLayer.shadowRadius = 1
        guideLayer.shadowOffset = .zero
        rootLayer.addSublayer(guideLayer)

        handleLayer.frame = bounds
        handleLayer.fillColor = NSColor.white.cgColor
        handleLayer.strokeColor = NSColor.controlAccentColor.cgColor
        handleLayer.lineWidth = 1.5
        rootLayer.addSublayer(handleLayer)

        CATransaction.commit()

        setupBadge()
        setupLoupe()
        setupModePill(state: pillState)
    }

    // MARK: - Session lifecycle

    func beginSession(
        layout: DisplaySpaceLayout,
        mode: CaptureMode,
        options: OverlayOptions,
        showsPill: Bool,
        hideScrimForAlignmentTest: Bool
    ) {
        self.layout = layout
        self.mode = mode
        self.options = options
        self.showsPill = showsPill && !hideScrimForAlignmentTest
        self.hideScrimForAlignmentTest = hideScrimForAlignmentTest
        windowsFrontToBack = []
        lastHoverPoint = nil
        resetInteraction()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrimLayer.fillColor = hideScrimForAlignmentTest
            ? NSColor.clear.cgColor
            : NSColor(calibratedWhite: 0, alpha: 0.42).cgColor
        CATransaction.commit()

        // A fresh tracking area per session, so a stale "mouse is inside" state never swallows the first events.
        if let trackingArea { removeTrackingArea(trackingArea) }
        let tracking = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
        trackingArea = tracking

        layoutPill()
        updateModeVisuals()
    }

    func setWindows(_ windows: [WindowCandidate]) {
        windowsFrontToBack = windows
        if !isDragging, adjustedRect == nil { updateWindowHoverAtCurrentMouse() }
    }

    func show(_ image: CGImage) {
        frozenImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        CATransaction.commit()
        updateModeVisuals()
        if let pt = localMousePoint {
            lastHoverPoint = pt
            updatePointerAids(at: pt, optionHeld: NSEvent.modifierFlags.contains(.option))
        }
    }

    /// Drops the full-display bitmap immediately; the view itself stays around for the next snip.
    func endSession() {
        frozenImage = nil
        windowsFrontToBack = []
        resetInteraction()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        loupeImageLayer.contents = nil
        CATransaction.commit()
    }

    private func resetInteraction() {
        dragOrigin = nil
        currentRect = nil
        freeformPoints.removeAll()
        hoveredWindow = nil
        isDragging = false
        isSpaceRepositioning = false
        adjustedRect = nil
        adjustDrag = nil
        adjustBar?.isHidden = true
        pillHostingView?.isHidden = !showsPill
        loupeContainer.isHidden = true
        hideBadge()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        freeformLayer.path = nil
        guideLayer.path = nil
        handleLayer.path = nil
        borderLayer.path = nil
        CATransaction.commit()
    }

    private var localMousePoint: CGPoint? {
        let mouse = AppKitGlobalPoint(NSEvent.mouseLocation)
        guard geometry.appKitFrame.rect.contains(mouse.cgPoint) else { return nil }
        let cg = layout.cgGlobal(from: mouse)
        return CGPoint(x: cg.x - geometry.cgBounds.rect.minX, y: cg.y - geometry.cgBounds.rect.minY)
    }

    func setAids(loupe: Bool, guides: Bool) {
        options.loupeAlwaysOn = loupe
        options.guidesOn = guides
        if let pt = localMousePoint { updatePointerAids(at: pt, optionHeld: false) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setupBadge() {
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.86).cgColor
        badgeContainer.layer?.cornerRadius = 6
        badgeContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        badgeContainer.layer?.borderWidth = 1
        badgeContainer.isHidden = true

        badgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        badgeLabel.textColor = .white
        badgeLabel.isBordered = false
        badgeLabel.isEditable = false
        badgeLabel.drawsBackground = false
        badgeContainer.addSubview(badgeLabel)
        addSubview(badgeContainer)
    }

    private func setupLoupe() {
        // 25x25 odd pixel patch × 4x integer zoom = 100x100 exact grid so the single center pixel sits
        // dead-center inside the 4x4 crosshair box.
        let size: CGFloat = 100
        let footerH: CGFloat = 20
        loupeContainer.frame = CGRect(x: 0, y: 0, width: size, height: size + footerH)
        loupeContainer.wantsLayer = true
        loupeContainer.layer?.cornerRadius = 10
        loupeContainer.layer?.masksToBounds = true
        loupeContainer.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.92).cgColor
        loupeContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor
        loupeContainer.layer?.borderWidth = 1.2
        loupeContainer.isHidden = true

        loupeImageLayer.frame = CGRect(x: 0, y: 0, width: size, height: size)
        loupeImageLayer.magnificationFilter = .nearest
        loupeImageLayer.minificationFilter = .nearest
        loupeImageLayer.contentsGravity = .resize
        loupeContainer.layer?.addSublayer(loupeImageLayer)

        loupeCrosshairLayer.frame = loupeImageLayer.frame
        let ch = CGMutablePath()
        let mid = size * 0.5
        ch.move(to: CGPoint(x: mid, y: 0)); ch.addLine(to: CGPoint(x: mid, y: mid - 2))
        ch.move(to: CGPoint(x: mid, y: mid + 2)); ch.addLine(to: CGPoint(x: mid, y: size))
        ch.move(to: CGPoint(x: 0, y: mid)); ch.addLine(to: CGPoint(x: mid - 2, y: mid))
        ch.move(to: CGPoint(x: mid + 2, y: mid)); ch.addLine(to: CGPoint(x: size, y: mid))
        ch.addRect(CGRect(x: mid - 2, y: mid - 2, width: 4, height: 4))
        loupeCrosshairLayer.path = ch
        loupeCrosshairLayer.strokeColor = NSColor.white.withAlphaComponent(0.86).cgColor
        loupeCrosshairLayer.fillColor = NSColor.clear.cgColor
        loupeCrosshairLayer.lineWidth = 1.0
        loupeContainer.layer?.addSublayer(loupeCrosshairLayer)

        loupeInfoLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        loupeInfoLabel.textColor = .white
        loupeInfoLabel.alignment = .center
        loupeInfoLabel.isBordered = false
        loupeInfoLabel.isEditable = false
        loupeInfoLabel.drawsBackground = false
        loupeInfoLabel.frame = CGRect(x: 2, y: size + 3, width: size - 4, height: 14)
        loupeContainer.addSubview(loupeInfoLabel)
        addSubview(loupeContainer)
    }

    private func updatePointerAids(at pt: CGPoint, optionHeld: Bool) {
        updateLoupe(atLocalPoint: pt, optionHeld: optionHeld)
        let path = CGMutablePath()
        if options.guidesOn, !hideScrimForAlignmentTest, adjustedRect == nil, mode != .window, mode != .fullScreen {
            let x = pt.x.rounded() + 0.5, y = pt.y.rounded() + 0.5
            path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: bounds.height))
            path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: bounds.width, y: y))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        guideLayer.path = path
        CATransaction.commit()
    }

    /// sRGB hex of the frozen pixel under `pt`.
    private func pixelHex(at pt: CGPoint) -> String? {
        guard let frozenImage else { return nil }
        let x = max(0, min(frozenImage.width - 1, Int(floor(pt.x * geometry.scaleFactor))))
        let y = max(0, min(frozenImage.height - 1, Int(floor(pt.y * geometry.scaleFactor))))
        guard let pixel = frozenImage.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let bytes = ImageEncoder.rgba8Bytes(for: pixel), bytes.count >= 3
        else { return nil }
        return String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
    }

    private func updateLoupe(atLocalPoint pt: CGPoint, optionHeld: Bool) {
        // Keep normal snipping calm & faithful to Windows 11; reveal the zoom loupe while holding ⌥ or once toggled with M.
        guard optionHeld || options.loupeAlwaysOn, !hideScrimForAlignmentTest, adjustedRect == nil, let frozenImage,
              (mode == .rectangle || mode == .freeform || mode == .scrolling || mode == .ocrQR)
        else {
            loupeContainer.isHidden = true
            return
        }
        if let pill = pillHostingView, !pill.isHidden, pill.frame.contains(pt) {
            loupeContainer.isHidden = true
            return
        }

        // Floor pixel lookup so cursor anywhere inside pixel (x,y) targets that exact pixel.
        let pxX = max(0, min(frozenImage.width - 1, Int(floor(pt.x * geometry.scaleFactor))))
        let pxY = max(0, min(frozenImage.height - 1, Int(floor(pt.y * geometry.scaleFactor))))
        let half = 12
        let patchDim = half * 2 + 1 // 25x25 odd patch so center pixel (12, 12) aligns dead-center!
        let desiredOriginX = pxX - half
        let desiredOriginY = pxY - half
        let imgBounds = CGRect(x: 0, y: 0, width: frozenImage.width, height: frozenImage.height)
        let desiredRect = CGRect(x: desiredOriginX, y: desiredOriginY, width: patchDim, height: patchDim)
        let srcRect = desiredRect.intersection(imgBounds)

        guard !srcRect.isNull, srcRect.width >= 1, srcRect.height >= 1,
              let cropped = frozenImage.cropping(to: srcRect)
        else { return }

        // Keep (pxX, pxY) strictly fixed at the center of the 25x25 patch even near display edges.
        let patchImage: CGImage
        if Int(srcRect.width) == patchDim && Int(srcRect.height) == patchDim {
            patchImage = cropped
        } else if let ctx = CGContext(
            data: nil,
            width: patchDim,
            height: patchDim,
            bitsPerComponent: 8,
            bytesPerRow: patchDim * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.setFillColor(SRGBColor(r: 0.08, g: 0.08, b: 0.10, a: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: patchDim, height: patchDim))
            let dx = srcRect.minX - desiredRect.minX
            // CG origin is bottom-left while srcRect/desiredRect are top-down.
            let dy = desiredRect.maxY - srcRect.maxY
            ctx.interpolationQuality = .none
            ctx.draw(cropped, in: CGRect(x: dx, y: dy, width: srcRect.width, height: srcRect.height))
            patchImage = ctx.makeImage() ?? cropped
        } else {
            patchImage = cropped
        }

        let hex = pixelHex(at: pt) ?? ""

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        loupeImageLayer.contents = patchImage
        CATransaction.commit()

        loupeInfoLabel.stringValue = "\(pxX),\(pxY) \(hex)"

        let lw = loupeContainer.frame.width
        let lh = loupeContainer.frame.height
        let offset: CGFloat = 22
        var lx = pt.x + offset
        var ly = pt.y + offset
        if lx + lw > bounds.width - 10 { lx = pt.x - lw - offset }
        if ly + lh > bounds.height - 10 { ly = pt.y - lh - offset }
        lx = max(10, min(bounds.width - lw - 10, lx))
        ly = max(geometry.safeAreaTop + 10, min(bounds.height - lh - 10, ly))
        loupeContainer.frame.origin = CGPoint(x: lx.rounded(), y: ly.rounded())
        loupeContainer.isHidden = false
    }

    private func setupModePill(state: OverlayModePillState) {
        let pillView = OverlayModePillView(
            state: state,
            onSelectMode: { [weak self] newMode in
                self?.onModeChangeRequested?(newMode)
            },
            onCancel: { [weak self] in
                self?.onCancel?()
            }
        )
        let hosting = NSHostingView(rootView: pillView)
        hosting.isHidden = true
        addSubview(hosting)
        pillHostingView = hosting
    }

    /// The hint line changes length with the mode, so re-center the pill whenever the mode changes.
    private func layoutPill() {
        guard let hosting = pillHostingView, showsPill else { return }
        let size = hosting.fittingSize
        hosting.frame = CGRect(
            x: ((bounds.width - size.width) / 2.0).rounded(),
            y: (geometry.safeAreaTop + 14.0).rounded(),
            width: size.width,
            height: size.height
        )
    }

    func setMode(_ newMode: CaptureMode) {
        guard mode != newMode || adjustedRect != nil else { return }
        mode = newMode
        resetInteraction()
        updateModeVisuals()
        layoutPill()
        window?.invalidateCursorRects(for: self)
    }

    // MARK: - Adjust before capturing

    /// Shows `rect` as an adjustable selection with handles and an action bar.
    func beginAdjusting(_ rect: CGRect) {
        let clamped = rect.intersection(bounds)
        guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else { return }
        resetInteraction()
        pillHostingView?.isHidden = true
        updateAdjusted(clamped)
    }

    private func updateAdjusted(_ rect: CGRect) {
        // Snap to whole pixels so the badge, the handles and the captured crop always agree.
        let scale = geometry.scaleFactor
        let x0 = (rect.minX * scale).rounded() / scale, y0 = (rect.minY * scale).rounded() / scale
        let x1 = (rect.maxX * scale).rounded() / scale, y1 = (rect.maxY * scale).rounded() / scale
        let snapped = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        adjustedRect = snapped
        updateScrimAndBorder(selectionRect: snapped, accentBorder: true)
        showDimensionsBadge(forLocalRect: snapped)

        let path = CGMutablePath()
        for handle in RectHandle.allCases {
            let p = handle.point(in: snapped)
            path.addEllipse(in: CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        handleLayer.path = path
        CATransaction.commit()

        layoutAdjustBar(around: snapped)
        window?.invalidateCursorRects(for: self)
    }

    private func layoutAdjustBar(around rect: CGRect) {
        let bar: NSHostingView<OverlayAdjustBarView>
        if let adjustBar {
            bar = adjustBar
        } else {
            bar = NSHostingView(rootView: OverlayAdjustBarView(
                onAction: { [weak self] in self?.commitAdjusted($0) },
                onCancel: { [weak self] in self?.onCancel?() }
            ))
            addSubview(bar)
            adjustBar = bar
        }
        let size = bar.fittingSize
        // Below the selection (clear of the size badge), else above it, else inside its bottom edge.
        var y = rect.maxY + 40
        if y + size.height > bounds.height - 10 { y = rect.minY - size.height - 12 }
        if y < geometry.safeAreaTop + 6 { y = rect.maxY - size.height - 14 }
        let x = max(10, min(bounds.width - size.width - 10, rect.midX - size.width * 0.5))
        bar.frame = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
        bar.isHidden = adjustDrag != nil
    }

    private func commitAdjusted(_ action: SnipAction) {
        guard let rect = adjustedRect else { return }
        onSelect?(.rectangle(display: geometry, localRect: rect, action: action))
    }

    private func nudgeAdjusted(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        guard var rect = adjustedRect else { return false }
        let step = (flags.contains(.shift) ? 10 : 1) / geometry.scaleFactor
        var dx: CGFloat = 0, dy: CGFloat = 0
        switch keyCode {
        case 123: dx = -step
        case 124: dx = step
        case 125: dy = step
        case 126: dy = -step
        default: return false
        }
        if flags.contains(.option) {
            rect.size.width = max(4, min(bounds.width - rect.minX, rect.width + dx))
            rect.size.height = max(4, min(bounds.height - rect.minY, rect.height + dy))
        } else {
            rect.origin.x = max(0, min(bounds.width - rect.width, rect.minX + dx))
            rect.origin.y = max(0, min(bounds.height - rect.height, rect.minY + dy))
        }
        updateAdjusted(rect)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard adjustedRect != nil, flags == .command else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": commitAdjusted(.copy)
        case "s": commitAdjusted(.save)
        case "e": commitAdjusted(.edit)
        case "p": commitAdjusted(.pin)
        case "t": commitAdjusted(.text)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func resetCursorRects() {
        let cursor: NSCursor = (mode == .window || mode == .fullScreen) ? .pointingHand : .crosshair
        addCursorRect(bounds, cursor: cursor)
        if let rect = adjustedRect {
            addCursorRect(rect, cursor: .openHand)
            for handle in RectHandle.allCases {
                let p = handle.point(in: rect)
                let position: NSCursor.FrameResizePosition
                switch handle {
                case .topLeft: position = .topLeft
                case .top: position = .top
                case .topRight: position = .topRight
                case .right: position = .right
                case .bottomRight: position = .bottomRight
                case .bottom: position = .bottom
                case .bottomLeft: position = .bottomLeft
                case .left: position = .left
                }
                addCursorRect(CGRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18), cursor: .frameResize(position: position, directions: .all))
            }
            if let bar = adjustBar, !bar.isHidden { addCursorRect(bar.frame, cursor: .arrow) }
        }
    }

    override func keyDown(with event: NSEvent) {
        if adjustedRect != nil {
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                commitAdjusted(.standard)
                return
            }
            if nudgeAdjusted(keyCode: event.keyCode, flags: event.modifierFlags) { return }
        }
        if event.modifierFlags.isDisjoint(with: [.command, .control, .option]), !event.isARepeat, !isDragging {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r":
                onRecallLastRegion?()
                return
            case "m":
                onToggleLoupe?()
                return
            case "g":
                onToggleGuides?()
                return
            case "c":
                if let pt = localMousePoint, let hex = pixelHex(at: pt) {
                    onSelect?(.color(display: geometry, hex: hex))
                }
                return
            default:
                break
            }
        }
        switch event.keyCode {
        case 53: // Escape
            onCancel?()
            return
        case 49: // Space
            if event.isARepeat { return }
            if isDragging && mode == .rectangle {
                isSpaceRepositioning = true
            } else if !isDragging {
                let next: CaptureMode = (mode == .window) ? .rectangle : .window
                onModeChangeRequested?(next)
            }
            return
        case 18: // 1
            onModeChangeRequested?(.rectangle)
            return
        case 19: // 2
            onModeChangeRequested?(.freeform)
            return
        case 20: // 3
            onModeChangeRequested?(.window)
            return
        case 21: // 4
            onModeChangeRequested?(.fullScreen)
            return
        case 23: // 5
            onModeChangeRequested?(.scrolling)
            return
        case 22: // 6
            onModeChangeRequested?(.ocrQR)
            return
        default:
            super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        if let pt = lastHoverPoint {
            updatePointerAids(at: pt, optionHeld: event.modifierFlags.contains(.option))
        }
        super.flagsChanged(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            isSpaceRepositioning = false
            return
        }
        super.keyUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func mouseEntered(with event: NSEvent) {
        // Ensure secondary displays also become key on hover so cursor rects and keyboard work seamlessly.
        if let win = window, !win.isKeyWindow {
            win.makeKey()
            win.makeFirstResponder(self)
            win.invalidateCursorRects(for: self)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard !hideScrimForAlignmentTest else { return }
        let pt = convert(event.locationInWindow, from: nil)
        lastHoverPoint = pt
        guard adjustedRect == nil else { return }
        switch mode {
        case .window, .rectangle:
            updateWindowHover(atLocalPoint: pt)
        case .fullScreen:
            updateFullScreenHover(active: true)
        case .freeform, .scrolling, .ocrQR:
            break
        }
        updatePointerAids(at: pt, optionHeld: event.modifierFlags.contains(.option))
    }

    override func mouseExited(with event: NSEvent) {
        loupeContainer.isHidden = true
        guideLayer.path = nil
        guard adjustedRect == nil, !isDragging else { return }
        if mode == .fullScreen {
            updateFullScreenHover(active: false)
        } else if mode == .window || mode == .rectangle {
            hoveredWindow = nil
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
            hideBadge()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        // Never start a selection if clicking inside the floating mode pill.
        if let pill = pillHostingView, !pill.isHidden, pill.frame.contains(pt) {
            return
        }
        if let rect = adjustedRect {
            if let bar = adjustBar, !bar.isHidden, bar.frame.contains(pt) { return }
            if let handle = RectHandle.hit(at: pt, in: rect, radius: 11) {
                adjustDrag = .resize(handle, original: rect)
                return
            }
            if rect.contains(pt) {
                if event.clickCount == 2 { commitAdjusted(.standard) } else { adjustDrag = .move(from: pt, original: rect) }
                return
            }
            // Dragging outside starts over, and the new selection lands back in the adjust step.
            resetInteraction()
            startedFromAdjust = true
        }

        pressPoint = pt
        dragTravel = 0
        switch mode {
        case .rectangle, .scrolling, .ocrQR:
            dragOrigin = pt
            lastDragPoint = pt
            currentRect = CGRect(origin: pt, size: .zero)
            isDragging = true
            isSpaceRepositioning = false
            pillHostingView?.isHidden = true
            updateScrimAndBorder(selectionRect: currentRect, accentBorder: mode != .rectangle)

        case .freeform:
            freeformPoints = [pt]
            isDragging = true
            pillHostingView?.isHidden = true
            updateFreeformPath()

        case .window:
            updateWindowHover(atLocalPoint: pt)
            if let hit = hoveredWindow {
                let optionHeld = event.modifierFlags.contains(.option)
                let requestIsolated = options.windowCaptureIsolatedDefault != optionHeld
                onSelect?(.window(display: geometry, candidate: hit.window, requestIsolated: requestIsolated))
            }
            // Clicking empty desktop in Window mode stays in the overlay instead of aborting the session.

        case .fullScreen:
            onSelect?(.fullScreen(display: geometry))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let clampedPt = CGPoint(
            x: max(0, min(bounds.width, pt.x)),
            y: max(0, min(bounds.height, pt.y))
        )
        lastHoverPoint = clampedPt
        if let adjustDrag {
            switch adjustDrag {
            case .move(let from, let original):
                var moved = original.offsetBy(dx: pt.x - from.x, dy: pt.y - from.y)
                moved.origin.x = max(0, min(bounds.width - moved.width, moved.minX))
                moved.origin.y = max(0, min(bounds.height - moved.height, moved.minY))
                updateAdjusted(moved)
            case .resize(let handle, let original):
                let resized = CropGeometry.resized(original, handle: handle, to: pt, aspect: nil, within: bounds)
                if resized.width >= 4, resized.height >= 4 { updateAdjusted(resized) }
            }
            return
        }
        guard isDragging else { return }
        dragTravel = max(dragTravel, abs(pt.x - pressPoint.x), abs(pt.y - pressPoint.y))

        switch mode {
        case .rectangle, .scrolling, .ocrQR:
            guard var origin = dragOrigin else { return }
            if isSpaceRepositioning, var rect = currentRect {
                let oldOrigin = rect.origin
                let dx = clampedPt.x - lastDragPoint.x
                let dy = clampedPt.y - lastDragPoint.y
                rect.origin.x = max(0, min(bounds.width - rect.width, rect.origin.x + dx))
                rect.origin.y = max(0, min(bounds.height - rect.height, rect.origin.y + dy))
                let appliedDx = rect.origin.x - oldOrigin.x
                let appliedDy = rect.origin.y - oldOrigin.y
                origin = CGPoint(x: origin.x + appliedDx, y: origin.y + appliedDy)
                dragOrigin = origin
                currentRect = rect
                lastDragPoint = clampedPt
                updateScrimAndBorder(selectionRect: rect, accentBorder: mode != .rectangle)
                showDimensionsBadge(forLocalRect: rect)
                return
            }

            var dx = clampedPt.x - origin.x
            var dy = clampedPt.y - origin.y
            if event.modifierFlags.contains(.shift) {
                let side = max(abs(dx), abs(dy))
                dx = dx >= 0 ? side : -side
                dy = dy >= 0 ? side : -side
            }
            let rect = CGRect(
                x: min(origin.x, origin.x + dx),
                y: min(origin.y, origin.y + dy),
                width: abs(dx),
                height: abs(dy)
            ).intersection(bounds)

            currentRect = rect
            lastDragPoint = clampedPt
            updateScrimAndBorder(selectionRect: rect, accentBorder: mode != .rectangle)
            showDimensionsBadge(forLocalRect: rect)
            updatePointerAids(at: clampedPt, optionHeld: event.modifierFlags.contains(.option))

        case .freeform:
            if let last = freeformPoints.last {
                let distSq = (clampedPt.x - last.x) * (clampedPt.x - last.x) + (clampedPt.y - last.y) * (clampedPt.y - last.y)
                if distSq >= 2.25 {
                    freeformPoints.append(clampedPt)
                    updateFreeformPath()
                }
            }
            updatePointerAids(at: clampedPt, optionHeld: event.modifierFlags.contains(.option))

        case .window, .fullScreen:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if adjustDrag != nil {
            adjustDrag = nil
            if let rect = adjustedRect { updateAdjusted(rect) }
            return
        }
        guard isDragging else { return }
        let restarted = startedFromAdjust
        let landsInAdjust = restarted || options.adjustByDefault != event.modifierFlags.contains(.control)
        startedFromAdjust = false
        defer {
            dragOrigin = nil
            currentRect = nil
            isDragging = false
            isSpaceRepositioning = false
        }

        switch mode {
        case .rectangle, .scrolling, .ocrQR:
            guard let rect = currentRect else {
                resetSelectionAndKeepOverlay()
                return
            }
            let pxRect = geometry.displayPixelRect(fromLocalFlippedRect: rect)
            let release = convert(event.locationInWindow, from: nil)
            let isClick = max(dragTravel, abs(release.x - pressPoint.x), abs(release.y - pressPoint.y)) <= Self.clickSlop
            guard !isClick, pxRect.rect.width >= 4, pxRect.rect.height >= 4 else {
                resetSelectionAndKeepOverlay()
                // A click takes the window under the pointer; on the bare desktop it just resets. A drag that ended up
                // too thin to capture also just resets: it never asked for the whole window.
                if isClick, mode == .rectangle, !restarted {
                    updateWindowHover(atLocalPoint: release)
                    if let hit = hoveredWindow {
                        onSelect?(.window(display: geometry, candidate: hit.window, requestIsolated: options.windowCaptureIsolatedDefault))
                    }
                }
                return
            }
            switch mode {
            case .scrolling:
                onSelect?(.scrolling(display: geometry, localRect: rect))
            case .ocrQR:
                onSelect?(.ocrQR(display: geometry, localRect: rect))
            default:
                if landsInAdjust {
                    beginAdjusting(rect)
                } else {
                    onSelect?(.rectangle(display: geometry, localRect: rect, action: .standard))
                }
            }

        case .freeform:
            let pts = freeformPoints
            freeformPoints.removeAll()
            guard pts.count >= 3 else {
                resetSelectionAndKeepOverlay()
                return
            }
            onSelect?(.freeform(display: geometry, localPoints: pts))

        case .window, .fullScreen:
            break
        }
    }

    private func resetSelectionAndKeepOverlay() {
        pillHostingView?.isHidden = !showsPill
        hideBadge()
        loupeContainer.isHidden = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        freeformLayer.path = nil
        CATransaction.commit()
        updateScrimAndBorder(selectionRect: nil, accentBorder: false)
    }

    private func updateModeVisuals() {
        hideBadge()
        loupeContainer.isHidden = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        freeformLayer.path = nil
        CATransaction.commit()

        switch mode {
        case .freeform, .scrolling, .ocrQR:
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
        case .window, .rectangle:
            updateWindowHoverAtCurrentMouse()
        case .fullScreen:
            let mouseAK = AppKitGlobalPoint(NSEvent.mouseLocation)
            let onThisDisplay = geometry.appKitFrame.rect.contains(mouseAK.cgPoint)
            updateFullScreenHover(active: onThisDisplay)
        }
    }

    private func updateWindowHoverAtCurrentMouse() {
        guard mode == .window || mode == .rectangle else { return }
        guard let localPt = localMousePoint else {
            hoveredWindow = nil
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
            hideBadge()
            return
        }
        updateWindowHover(atLocalPoint: localPt)
    }

    private func updateWindowHover(atLocalPoint localPt: CGPoint) {
        guard !hideScrimForAlignmentTest else { return }
        let cgPt = CGGlobalPoint(
            x: geometry.cgBounds.rect.minX + localPt.x,
            y: geometry.cgBounds.rect.minY + localPt.y
        )
        guard let hit = WindowHitTester.hitTest(at: cgPt, in: windowsFrontToBack) else {
            hoveredWindow = nil
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
            hideBadge()
            return
        }
        hoveredWindow = hit
        let localRect = geometry.localFlippedRect(fromCGGlobal: hit.window.cgBounds)
        guard !localRect.isEmpty else {
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
            hideBadge()
            return
        }
        if mode == .rectangle {
            // Outline only: the screen stays dimmed because a drag is still the main gesture here.
            updateScrimAndBorder(selectionRect: localRect, accentBorder: true, reveals: false)
            return
        }
        updateScrimAndBorder(selectionRect: localRect, accentBorder: true)

        let px = geometry.displayPixelRect(fromLocalFlippedRect: localRect)
        let w = Int(px.rect.width)
        let h = Int(px.rect.height)
        let titlePart = hit.window.ownerName.isEmpty ? "Window" : hit.window.ownerName
        let text: String
        if hit.isOverlappedByHigherWindow && !options.windowCaptureIsolatedDefault {
            text = "\(titlePart) (\(w)×\(h)) · Overlapped — ⌥-click for clean window"
        } else if options.windowCaptureIsolatedDefault {
            text = "\(titlePart) (\(w)×\(h)) · Isolated (⌥ for frozen)"
        } else {
            text = "\(titlePart) (\(w)×\(h)) · ⌥ for clean window"
        }
        showBadge(text: text, anchoredTo: localRect)
    }

    private func updateFullScreenHover(active: Bool) {
        if active {
            updateScrimAndBorder(selectionRect: bounds.insetBy(dx: 2, dy: 2), accentBorder: true)
            showBadge(
                text: "Click to capture display (\(geometry.pixelWidth)×\(geometry.pixelHeight))",
                anchoredTo: CGRect(x: bounds.midX - 100, y: geometry.safeAreaTop + 62, width: 200, height: 1)
            )
        } else {
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
            hideBadge()
        }
    }

    private func updateFreeformPath() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let path = CGMutablePath()
        if let first = freeformPoints.first {
            path.move(to: first)
            for pt in freeformPoints.dropFirst() {
                path.addLine(to: pt)
            }
        }
        freeformLayer.path = path

        let scrimPath = CGMutablePath()
        scrimPath.addRect(bounds)
        if freeformPoints.count >= 3 {
            let closed = path.mutableCopy()!
            closed.closeSubpath()
            scrimPath.addPath(closed)
        }
        scrimLayer.path = scrimPath
        borderLayer.path = nil

        CATransaction.commit()
    }

    private func updateScrimAndBorder(selectionRect: CGRect?, accentBorder: Bool, reveals: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let scrimPath = CGMutablePath()
        scrimPath.addRect(bounds)
        if reveals, let selectionRect, !selectionRect.isEmpty {
            scrimPath.addRect(selectionRect)
        }
        scrimLayer.path = scrimPath

        if let selectionRect, !selectionRect.isEmpty, !hideScrimForAlignmentTest {
            borderLayer.strokeColor = accentBorder
                ? NSColor.controlAccentColor.cgColor
                : NSColor.white.withAlphaComponent(0.96).cgColor
            borderLayer.lineWidth = accentBorder ? 2.5 : 1.5
            borderLayer.path = CGPath(rect: selectionRect.insetBy(dx: -0.5, dy: -0.5), transform: nil)
        } else {
            borderLayer.path = nil
        }

        CATransaction.commit()
    }

    private func showDimensionsBadge(forLocalRect rect: CGRect) {
        let px = geometry.displayPixelRect(fromLocalFlippedRect: rect)
        let w = Int(px.rect.width)
        let h = Int(px.rect.height)
        guard w > 0, h > 0 else {
            hideBadge()
            return
        }
        let prefix: String
        switch mode {
        case .scrolling: prefix = "Scroll · "
        case .ocrQR: prefix = "OCR/QR · "
        default: prefix = ""
        }
        showBadge(text: "\(prefix)\(w) × \(h)", anchoredTo: rect)
    }

    private func showBadge(text: String, anchoredTo rect: CGRect) {
        guard !hideScrimForAlignmentTest else { return }
        badgeLabel.stringValue = text
        badgeLabel.sizeToFit()

        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let bw = badgeLabel.frame.width + padX * 2
        let bh = badgeLabel.frame.height + padY * 2

        badgeLabel.frame = CGRect(x: padX, y: padY, width: badgeLabel.frame.width, height: badgeLabel.frame.height)

        var x = rect.minX
        var y = rect.maxY + 8
        if y + bh > bounds.height - 12 {
            y = max(geometry.safeAreaTop + 10, rect.minY - bh - 8)
        }
        x = max(12, min(bounds.width - bw - 12, x))
        badgeContainer.frame = CGRect(x: x.rounded(), y: y.rounded(), width: bw.rounded(), height: bh.rounded())
        badgeContainer.isHidden = false
    }

    private func hideBadge() {
        badgeContainer.isHidden = true
    }
}

/// Lockout watchdog: while a `.screenSaver`-level overlay is up, pings the main thread every
/// 0.5 s from a background queue using a monotonic clock and calls `_exit(1)` if stalled for 3 s.
private nonisolated final class OverlayWatchdog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.kmedved.SnippingTool.overlay-watchdog", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var lastHeartbeatNs: UInt64 = 0
    private var isActive = false
    private let timeoutNs: UInt64 = 3_000_000_000

    func start() {
        lock.lock()
        guard !isActive else {
            lock.unlock()
            return
        }
        isActive = true
        lastHeartbeatNs = DispatchTime.now().uptimeNanoseconds
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = t
        lock.unlock()
        t.resume()
    }

    func stop() {
        lock.lock()
        isActive = false
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let active = isActive
        let elapsedNs = now >= lastHeartbeatNs ? (now - lastHeartbeatNs) : 0
        lock.unlock()

        guard active else { return }
        if elapsedNs > timeoutNs {
            let ageSec = Double(elapsedNs) / 1_000_000_000.0
            fputs("[SnippingTool] WATCHDOG: Main thread stalled for \(String(format: "%.2f", ageSec))s while overlay active — exiting to prevent lockout.\n", stderr)
            _exit(1)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.isActive {
                self.lastHeartbeatNs = DispatchTime.now().uptimeNanoseconds
            }
            self.lock.unlock()
        }
    }
}

enum OverlayOutcome {
    case captured(image: CGImage, scaleFactor: CGFloat, mode: CaptureMode, displayGeometry: DisplayGeometry, localRect: CGRect?, action: SnipAction)
    case capturedFrozenWindow(candidate: WindowCandidate, frozenCrop: CGImage, scaleFactor: CGFloat, displayGeometry: DisplayGeometry)
    case requestedIsolatedWindow(candidate: WindowCandidate, fallbackImage: CGImage, scaleFactor: CGFloat, displayGeometry: DisplayGeometry)
    case scrollingSelected(displayGeometry: DisplayGeometry, localRect: CGRect, initialCrop: CGImage)
    case ocrQRSelected(image: CGImage, displayGeometry: DisplayGeometry)
    case pickedColor(hex: String, displayGeometry: DisplayGeometry)
    case cancelled
}

/// Manages one borderless overlay panel per display for a frozen-screen capture session.
///
/// Panels are built ahead of time and reused. `begin` puts them on screen while the capture runs, already dimming
/// the live desktop when they are known to be left out of the shot, and `reveal` freezes each display the moment
/// its own frame arrives, so nothing waits for the slowest display.
final class OverlayController {
    private struct Stage {
        let panel: OverlayPanel
        let view: OverlayCanvasView
    }

    private struct Session {
        let id = UUID()
        let layout: DisplaySpaceLayout
        let pillDisplayID: UInt32?
        let startedAt: CFAbsoluteTime
        var options: OverlayOptions
        var frames: [UInt32: FrozenDisplayFrame] = [:]
        let onModeChanged: ((CaptureMode) -> Void)?
        let completion: (OverlayOutcome) -> Void
    }

    private var stages: [UInt32: Stage] = [:]
    private var session: Session?
    private let pillState = OverlayModePillState(mode: .rectangle)
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObserver: NSObjectProtocol?
    private var idleCancelTimer: Timer?
    private let watchdog = OverlayWatchdog()

    /// Time from `startedAt` until the screen dimmed and until the first display was frozen and usable.
    private(set) var lastDimMs: Double = 0
    private(set) var lastRevealMs: Double = 0

    /// Called when the loupe or guides are toggled from the overlay, so the choice sticks.
    var onAidsChanged: ((_ loupe: Bool, _ guides: Bool) -> Void)?

    var isPresenting: Bool { session != nil }

    /// Builds the panels and pays their first-display cost now instead of on the first hotkey press.
    func prewarm(layout: DisplaySpaceLayout) {
        guard session == nil else { return }
        prepareStages(for: layout)
        for stage in stages.values {
            stage.panel.orderFrontRegardless()
            stage.panel.displayIfNeeded()
        }
        CATransaction.flush()
        for stage in stages.values { stage.panel.orderOut(nil) }
    }

    private func prepareStages(for layout: DisplaySpaceLayout) {
        for (id, stage) in stages where layout.display(forID: id) != stage.view.geometry {
            stage.panel.orderOut(nil)
            stage.panel.contentView = nil
            stage.panel.close()
            stages[id] = nil
        }
        for display in layout.displays where stages[display.displayID] == nil {
            let panel = OverlayPanel()
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.setFrame(display.appKitFrame.rect, display: false)
            let view = OverlayCanvasView(geometry: display, pillState: pillState)
            view.onSelect = { [weak self] in self?.handleSelection($0) }
            view.onModeChangeRequested = { [weak self] in self?.switchMode(to: $0) }
            view.onRecallLastRegion = { [weak self] in self?.recallLastRegion() }
            view.onToggleLoupe = { [weak self] in self?.toggleAids(loupe: true) }
            view.onToggleGuides = { [weak self] in self?.toggleAids(loupe: false) }
            view.onCancel = { [weak self] in self?.dismiss(outcome: .cancelled) }
            panel.contentView = view
            stages[display.displayID] = Stage(panel: panel, view: view)
        }
    }

    /// Starts a session and returns its token. With `dimsImmediately` the dimming and toolbar appear at once over
    /// the live desktop; only pass it when the capture leaves this app's windows out. The pointer and keyboard
    /// stay with the app underneath until `reveal`.
    @discardableResult
    func begin(
        layout: DisplaySpaceLayout,
        initialMode: CaptureMode,
        options: OverlayOptions = OverlayOptions(),
        hideScrimForAlignmentTest: Bool = false,
        dimsImmediately: Bool = false,
        startedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        onModeChanged: ((CaptureMode) -> Void)? = nil,
        completion: @escaping (OverlayOutcome) -> Void
    ) -> UUID {
        dismiss(outcome: nil)
        prepareStages(for: layout)
        pillState.mode = initialMode

        let mouse = AppKitGlobalPoint(NSEvent.mouseLocation)
        let pillDisplayID = (layout.displayContaining(appKitPoint: mouse) ?? layout.displays.first)?.displayID
        let session = Session(
            layout: layout,
            pillDisplayID: pillDisplayID,
            startedAt: startedAt,
            options: options,
            onModeChanged: onModeChanged,
            completion: completion
        )
        self.session = session

        for (id, stage) in stages {
            stage.view.beginSession(
                layout: layout,
                mode: initialMode,
                options: options,
                showsPill: id == pillDisplayID,
                hideScrimForAlignmentTest: hideScrimForAlignmentTest
            )
            if dimsImmediately { stage.panel.alphaValue = 1 }
            stage.panel.orderFrontRegardless()
        }
        if dimsImmediately {
            CATransaction.flush()
            lastDimMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0
        }
        installSafetyObservers()
        return session.id
    }

    func setWindows(_ windows: [WindowCandidate], for token: UUID) {
        guard session?.id == token else { return }
        for stage in stages.values { stage.view.setWindows(windows) }
    }

    func reveal(_ frame: FrozenDisplayFrame, for token: UUID) {
        let id = frame.geometry.displayID
        guard session?.id == token, let stage = stages[id] else { return }
        let isFirst = session?.frames.isEmpty == true
        session?.frames[id] = frame

        stage.view.show(frame.image)
        CATransaction.flush()
        stage.panel.alphaValue = 1
        stage.panel.ignoresMouseEvents = false
        if isFirst || id == session?.pillDisplayID {
            makeKey(stage)
        }
        if isFirst, let session {
            watchdog.start()
            lastRevealMs = (CFAbsoluteTimeGetCurrent() - session.startedAt) * 1000.0
            fputs(String(format: "[SnippingTool] Overlay visible %.1f ms after trigger\n", lastRevealMs), stderr)
        }
    }

    /// Clears the dimming from any display whose capture never arrived.
    func hideDisplaysWithoutFrame(for token: UUID) {
        guard let session, session.id == token else { return }
        for (id, stage) in stages where session.frames[id] == nil { stage.panel.orderOut(nil) }
    }

    /// Shows an already finished snapshot in one go.
    func present(
        snapshot: FrozenScreenSnapshot,
        initialMode: CaptureMode = .rectangle,
        options: OverlayOptions = OverlayOptions(),
        hideScrimForAlignmentTest: Bool = false,
        completion: @escaping (OverlayOutcome) -> Void
    ) {
        let token = begin(
            layout: snapshot.layout,
            initialMode: initialMode,
            options: options,
            hideScrimForAlignmentTest: hideScrimForAlignmentTest,
            completion: completion
        )
        setWindows(snapshot.windowsFrontToBack, for: token)
        for frame in snapshot.framesByDisplayID.values { reveal(frame, for: token) }
    }

    private func makeKey(_ stage: Stage) {
        stage.panel.makeKey()
        stage.panel.makeFirstResponder(stage.view)
        stage.panel.invalidateCursorRects(for: stage.view)
    }

    private func switchMode(to newMode: CaptureMode) {
        pillState.mode = newMode
        for stage in stages.values { stage.view.setMode(newMode) }
        session?.onModeChanged?(newMode)
    }

    private func recallLastRegion() {
        guard let region = session?.options.lastRegion,
              session?.frames[region.displayID] != nil,
              let stage = stages[region.displayID]
        else {
            NSSound.beep()
            return
        }
        switchMode(to: .rectangle)
        stage.view.beginAdjusting(region.localRect)
        makeKey(stage)
    }

    private func toggleAids(loupe: Bool) {
        guard var options = session?.options else { return }
        if loupe { options.loupeAlwaysOn.toggle() } else { options.guidesOn.toggle() }
        session?.options = options
        for stage in stages.values { stage.view.setAids(loupe: options.loupeAlwaysOn, guides: options.guidesOn) }
        onAidsChanged?(options.loupeAlwaysOn, options.guidesOn)
    }

    func dismiss(outcome: OverlayOutcome? = .cancelled) {
        guard let ended = session else { return }
        session = nil
        watchdog.stop()
        removeSafetyObservers()
        for stage in stages.values {
            stage.panel.alphaValue = 0
            stage.panel.ignoresMouseEvents = true
            stage.panel.orderOut(nil)
            // Release full-display frozen buffers immediately; keep the panel for the next snip.
            stage.view.endSession()
        }
        if let outcome { ended.completion(outcome) }
    }

    private func handleSelection(_ result: OverlaySelectionResult) {
        switch result {
        case .color(let geometry, let hex):
            dismiss(outcome: .pickedColor(hex: hex, displayGeometry: geometry))

        case .rectangle(let geometry, let localRect, let action):
            guard let frozenFrame = session?.frames[geometry.displayID] else {
                dismiss(outcome: .cancelled)
                return
            }
            let pixelRect = geometry.displayPixelRect(fromLocalFlippedRect: localRect)
            guard let cropped = ImageEncoder.cropAndConvertToSRGB(frozenFrame.image, pixelRect: pixelRect) else {
                dismiss(outcome: .cancelled)
                return
            }
            dismiss(outcome: .captured(image: cropped, scaleFactor: geometry.scaleFactor, mode: .rectangle, displayGeometry: geometry, localRect: localRect, action: action))

        case .scrolling(let geometry, let localRect):
            guard let frozenFrame = session?.frames[geometry.displayID] else {
                dismiss(outcome: .cancelled)
                return
            }
            let pixelRect = geometry.displayPixelRect(fromLocalFlippedRect: localRect)
            guard let initialCrop = ImageEncoder.cropAndConvertToSRGB(frozenFrame.image, pixelRect: pixelRect) else {
                dismiss(outcome: .cancelled)
                return
            }
            dismiss(outcome: .scrollingSelected(displayGeometry: geometry, localRect: localRect, initialCrop: initialCrop))

        case .ocrQR(let geometry, let localRect):
            guard let frozenFrame = session?.frames[geometry.displayID] else {
                dismiss(outcome: .cancelled)
                return
            }
            let pixelRect = geometry.displayPixelRect(fromLocalFlippedRect: localRect)
            guard let cropped = ImageEncoder.cropAndConvertToSRGB(frozenFrame.image, pixelRect: pixelRect) else {
                dismiss(outcome: .cancelled)
                return
            }
            dismiss(outcome: .ocrQRSelected(image: cropped, displayGeometry: geometry))

        case .freeform(let geometry, let localPoints):
            guard let frozenFrame = session?.frames[geometry.displayID] else {
                dismiss(outcome: .cancelled)
                return
            }
            guard let clipped = FreeformMask.extractFreeformSnip(
                from: frozenFrame.image,
                localFlippedPoints: localPoints,
                display: geometry
            ) else {
                dismiss(outcome: .cancelled)
                return
            }
            dismiss(outcome: .captured(image: clipped, scaleFactor: geometry.scaleFactor, mode: .freeform, displayGeometry: geometry, localRect: nil, action: .standard))

        case .window(let geometry, let candidate, let requestIsolated):
            guard let frozenFrame = session?.frames[geometry.displayID] else {
                dismiss(outcome: .cancelled)
                return
            }
            let pixelRect = geometry.displayPixelRect(fromCGGlobal: candidate.cgBounds)
            guard let frozenCrop = ImageEncoder.cropAndConvertToSRGB(frozenFrame.image, pixelRect: pixelRect) else {
                dismiss(outcome: .cancelled)
                return
            }
            if requestIsolated {
                dismiss(outcome: .requestedIsolatedWindow(
                    candidate: candidate,
                    fallbackImage: frozenCrop,
                    scaleFactor: geometry.scaleFactor,
                    displayGeometry: geometry
                ))
            } else {
                dismiss(outcome: .capturedFrozenWindow(
                    candidate: candidate,
                    frozenCrop: frozenCrop,
                    scaleFactor: geometry.scaleFactor,
                    displayGeometry: geometry
                ))
            }

        case .fullScreen(let geometry):
            guard let frozenFrame = session?.frames[geometry.displayID],
                  let srgb = ImageEncoder.convertToSRGB(frozenFrame.image)
            else {
                dismiss(outcome: .cancelled)
                return
            }
            dismiss(outcome: .captured(image: srgb, scaleFactor: geometry.scaleFactor, mode: .fullScreen, displayGeometry: geometry, localRect: nil, action: .standard))
        }
    }

    private func installSafetyObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let cancelNames: [NSNotification.Name] = [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.willSleepNotification,
        ]
        for name in cancelNames {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.dismiss(outcome: .cancelled)
                }
            }
            workspaceObservers.append(token)
        }

        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.dismiss(outcome: .cancelled)
            }
        }
        workspaceObservers.append(screenToken)

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.dismiss(outcome: .cancelled)
            }
        }

        let timer = Timer(timeInterval: 300, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.dismiss(outcome: .cancelled)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleCancelTimer = timer
    }

    private func removeSafetyObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsCenter.removeObserver(token)
            NotificationCenter.default.removeObserver(token)
        }
        workspaceObservers.removeAll()
        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
            self.distributedObserver = nil
        }
        idleCancelTimer?.invalidate()
        idleCancelTimer = nil
    }
}
