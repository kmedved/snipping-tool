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
        isOpaque = true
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

enum OverlaySelectionResult {
    case rectangle(display: DisplayGeometry, localRect: CGRect)
    case freeform(display: DisplayGeometry, localPoints: [CGPoint])
    case window(display: DisplayGeometry, candidate: WindowCandidate, requestIsolated: Bool)
    case fullScreen(display: DisplayGeometry)
    case scrolling(display: DisplayGeometry, localRect: CGRect)
    case ocrQR(display: DisplayGeometry, localRect: CGRect)
}

/// Flipped display-local overlay view displaying the frozen frame via `layer.contents`
/// with a `CAShapeLayer` even-odd dimming scrim and support for all 4 capture modes.
final class OverlayCanvasView: NSView {
    let geometry: DisplayGeometry
    let layout: DisplaySpaceLayout
    let windowsFrontToBack: [WindowCandidate]
    let hideScrimForAlignmentTest: Bool
    var windowCaptureIsolatedDefault: Bool

    private let imageLayer = CALayer()
    private let scrimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let freeformLayer = CAShapeLayer()
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let loupeContainer = NSView()
    private let loupeImageLayer = CALayer()
    private let loupeCrosshairLayer = CAShapeLayer()
    private let loupeInfoLabel = NSTextField(labelWithString: "")
    private let frozenImage: CGImage
    private var pillHostingView: NSHostingView<OverlayModePillView>?

    private var mode: CaptureMode
    private var dragOrigin: CGPoint?
    private var currentRect: CGRect?
    private var freeformPoints: [CGPoint] = []
    private var hoveredWindow: WindowHitResult?
    private var isSpaceRepositioning = false
    private var lastDragPoint: CGPoint = .zero
    private var lastHoverPoint: CGPoint?
    private var isDragging = false

    var onSelect: ((OverlaySelectionResult) -> Void)?
    var onModeChangeRequested: ((CaptureMode) -> Void)?
    var onCancel: (() -> Void)?

    init(
        frame: CGRect,
        frozenFrame: FrozenDisplayFrame,
        layout: DisplaySpaceLayout,
        windowsFrontToBack: [WindowCandidate],
        initialMode: CaptureMode,
        windowCaptureIsolatedDefault: Bool,
        showModePill: Bool,
        pillState: OverlayModePillState,
        hideScrimForAlignmentTest: Bool = false
    ) {
        self.geometry = frozenFrame.geometry
        self.frozenImage = frozenFrame.image
        self.layout = layout
        self.windowsFrontToBack = windowsFrontToBack
        self.mode = initialMode
        self.windowCaptureIsolatedDefault = windowCaptureIsolatedDefault
        self.hideScrimForAlignmentTest = hideScrimForAlignmentTest
        super.init(frame: frame)

        wantsLayer = true
        let rootLayer = CALayer()
        rootLayer.isGeometryFlipped = true
        self.layer = rootLayer

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        imageLayer.frame = bounds
        imageLayer.contents = frozenFrame.image
        imageLayer.contentsScale = frozenFrame.geometry.scaleFactor
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .nearest
        imageLayer.minificationFilter = .nearest
        rootLayer.addSublayer(imageLayer)

        scrimLayer.frame = bounds
        scrimLayer.fillRule = .evenOdd
        scrimLayer.fillColor = hideScrimForAlignmentTest
            ? NSColor.clear.cgColor
            : NSColor(calibratedWhite: 0, alpha: 0.42).cgColor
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

        CATransaction.commit()

        setupBadge()
        if !hideScrimForAlignmentTest {
            setupLoupe()
        }
        if showModePill && !hideScrimForAlignmentTest {
            setupModePill(state: pillState)
        }

        let tracking = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)

        updateModeVisuals()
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

    private func updateLoupe(atLocalPoint pt: CGPoint, optionHeld: Bool) {
        // Keep normal snipping calm & faithful to Windows 11; reveal precision zoom loupe while holding Option (⌥).
        guard optionHeld, !hideScrimForAlignmentTest,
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

        // Read center pixel sRGB HEX
        var hex = ""
        if let centerImg = frozenImage.cropping(to: CGRect(x: pxX, y: pxY, width: 1, height: 1)),
           let bytes = ImageEncoder.rgba8Bytes(for: centerImg),
           bytes.count >= 3
        {
            hex = String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
        }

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
        let size = hosting.fittingSize
        let x = ((bounds.width - size.width) / 2.0).rounded()
        let y = (geometry.safeAreaTop + 14.0).rounded()
        hosting.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        addSubview(hosting)
        pillHostingView = hosting
    }

    func setMode(_ newMode: CaptureMode) {
        guard mode != newMode else { return }
        mode = newMode
        dragOrigin = nil
        currentRect = nil
        freeformPoints.removeAll()
        hoveredWindow = nil
        isDragging = false
        isSpaceRepositioning = false
        pillHostingView?.isHidden = false
        updateModeVisuals()
        window?.invalidateCursorRects(for: self)

        if mode == .window {
            updateWindowHoverAtCurrentMouse()
        }
    }

    override func resetCursorRects() {
        let cursor: NSCursor = (mode == .window || mode == .fullScreen) ? .pointingHand : .crosshair
        addCursorRect(bounds, cursor: cursor)
    }

    override func keyDown(with event: NSEvent) {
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
            updateLoupe(atLocalPoint: pt, optionHeld: event.modifierFlags.contains(.option))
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
        switch mode {
        case .window:
            loupeContainer.isHidden = true
            updateWindowHover(atLocalPoint: pt)
        case .fullScreen:
            loupeContainer.isHidden = true
            updateFullScreenHover(active: true)
        case .rectangle, .freeform, .scrolling, .ocrQR:
            updateLoupe(atLocalPoint: pt, optionHeld: event.modifierFlags.contains(.option))
        }
    }

    override func mouseExited(with event: NSEvent) {
        loupeContainer.isHidden = true
        if mode == .fullScreen {
            updateFullScreenHover(active: false)
        } else if mode == .window {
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
                let requestIsolated = windowCaptureIsolatedDefault != optionHeld
                onSelect?(.window(display: geometry, candidate: hit.window, requestIsolated: requestIsolated))
            }
            // Clicking empty desktop in Window mode stays in the overlay instead of aborting the session.

        case .fullScreen:
            onSelect?(.fullScreen(display: geometry))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let clampedPt = CGPoint(
            x: max(0, min(bounds.width, pt.x)),
            y: max(0, min(bounds.height, pt.y))
        )
        lastHoverPoint = clampedPt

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
            updateLoupe(atLocalPoint: clampedPt, optionHeld: event.modifierFlags.contains(.option))

        case .freeform:
            if let last = freeformPoints.last {
                let distSq = (clampedPt.x - last.x) * (clampedPt.x - last.x) + (clampedPt.y - last.y) * (clampedPt.y - last.y)
                if distSq >= 2.25 {
                    freeformPoints.append(clampedPt)
                    updateFreeformPath()
                }
            }
            updateLoupe(atLocalPoint: clampedPt, optionHeld: event.modifierFlags.contains(.option))

        case .window, .fullScreen:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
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
            guard pxRect.rect.width >= 4, pxRect.rect.height >= 4 else {
                // Stray tiny click resets the selection and keeps the overlay active (Esc or right-click cancels).
                resetSelectionAndKeepOverlay()
                return
            }
            switch mode {
            case .scrolling:
                onSelect?(.scrolling(display: geometry, localRect: rect))
            case .ocrQR:
                onSelect?(.ocrQR(display: geometry, localRect: rect))
            default:
                onSelect?(.rectangle(display: geometry, localRect: rect))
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
        pillHostingView?.isHidden = false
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
        case .rectangle, .freeform, .scrolling, .ocrQR:
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
        case .window:
            updateWindowHoverAtCurrentMouse()
        case .fullScreen:
            let mouseAK = AppKitGlobalPoint(NSEvent.mouseLocation)
            let onThisDisplay = geometry.appKitFrame.rect.contains(mouseAK.cgPoint)
            updateFullScreenHover(active: onThisDisplay)
        }
    }

    private func updateWindowHoverAtCurrentMouse() {
        let mouseAK = AppKitGlobalPoint(NSEvent.mouseLocation)
        guard geometry.appKitFrame.rect.contains(mouseAK.cgPoint) else {
            hoveredWindow = nil
            updateScrimAndBorder(selectionRect: nil, accentBorder: false)
            hideBadge()
            return
        }
        let cgPt = layout.cgGlobal(from: mouseAK)
        let localPt = CGPoint(
            x: cgPt.x - geometry.cgBounds.rect.minX,
            y: cgPt.y - geometry.cgBounds.rect.minY
        )
        updateWindowHover(atLocalPoint: localPt)
    }

    private func updateWindowHover(atLocalPoint localPt: CGPoint) {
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
        updateScrimAndBorder(selectionRect: localRect, accentBorder: true)

        let px = geometry.displayPixelRect(fromLocalFlippedRect: localRect)
        let w = Int(px.rect.width)
        let h = Int(px.rect.height)
        let titlePart = hit.window.ownerName.isEmpty ? "Window" : hit.window.ownerName
        let text: String
        if hit.isOverlappedByHigherWindow && !windowCaptureIsolatedDefault {
            text = "\(titlePart) (\(w)×\(h)) · Overlapped — ⌥-click for clean window"
        } else if windowCaptureIsolatedDefault {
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

    private func updateScrimAndBorder(selectionRect: CGRect?, accentBorder: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let scrimPath = CGMutablePath()
        scrimPath.addRect(bounds)
        if let selectionRect, !selectionRect.isEmpty {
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
    case captured(image: CGImage, scaleFactor: CGFloat, mode: CaptureMode, displayGeometry: DisplayGeometry, localRect: CGRect?)
    case capturedFrozenWindow(candidate: WindowCandidate, frozenCrop: CGImage, scaleFactor: CGFloat, displayGeometry: DisplayGeometry)
    case requestedIsolatedWindow(candidate: WindowCandidate, fallbackImage: CGImage, scaleFactor: CGFloat, displayGeometry: DisplayGeometry)
    case scrollingSelected(displayGeometry: DisplayGeometry, localRect: CGRect, initialCrop: CGImage)
    case ocrQRSelected(image: CGImage, displayGeometry: DisplayGeometry)
    case cancelled
}

/// Manages one borderless overlay panel per display for a frozen-screen capture session.
final class OverlayController {
    private var panels: [UInt32: OverlayPanel] = [:]
    private var views: [UInt32: OverlayCanvasView] = [:]
    private var activeSnapshot: FrozenScreenSnapshot?
    private var pillState = OverlayModePillState(mode: .rectangle)
    private var completion: ((OverlayOutcome) -> Void)?
    private var onModeChanged: ((CaptureMode) -> Void)?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObserver: NSObjectProtocol?
    private var idleCancelTimer: Timer?
    private let watchdog = OverlayWatchdog()

    var isPresenting: Bool { !panels.isEmpty }

    func present(
        snapshot: FrozenScreenSnapshot,
        initialMode: CaptureMode = .rectangle,
        windowCaptureIsolatedDefault: Bool = false,
        hideScrimForAlignmentTest: Bool = false,
        onModeChanged: ((CaptureMode) -> Void)? = nil,
        completion: @escaping (OverlayOutcome) -> Void
    ) {
        dismiss(outcome: nil)

        let showStart = CFAbsoluteTimeGetCurrent()
        self.activeSnapshot = snapshot
        self.completion = completion
        self.onModeChanged = onModeChanged
        self.pillState = OverlayModePillState(mode: initialMode)

        let mouseLocation = AppKitGlobalPoint(NSEvent.mouseLocation)
        let preferredDisplayID = snapshot.layout.displayContaining(appKitPoint: mouseLocation)?.displayID
        let presentedDisplays = snapshot.layout.displays.filter { snapshot.framesByDisplayID[$0.displayID] != nil }
        let pillDisplayID: UInt32?
        if let preferredDisplayID, presentedDisplays.contains(where: { $0.displayID == preferredDisplayID }) {
            pillDisplayID = preferredDisplayID
        } else {
            pillDisplayID = presentedDisplays.first?.displayID
        }

        for display in presentedDisplays {
            guard let frozenFrame = snapshot.framesByDisplayID[display.displayID] else { continue }
            let panel = OverlayPanel()
            panel.setFrame(display.appKitFrame.rect, display: false)

            let view = OverlayCanvasView(
                frame: CGRect(origin: .zero, size: display.appKitFrame.rect.size),
                frozenFrame: frozenFrame,
                layout: snapshot.layout,
                windowsFrontToBack: snapshot.windowsFrontToBack,
                initialMode: initialMode,
                windowCaptureIsolatedDefault: windowCaptureIsolatedDefault,
                showModePill: display.displayID == pillDisplayID,
                pillState: pillState,
                hideScrimForAlignmentTest: hideScrimForAlignmentTest
            )
            view.onSelect = { [weak self] result in
                self?.handleSelection(result)
            }
            view.onModeChangeRequested = { [weak self] newMode in
                self?.switchMode(to: newMode)
            }
            view.onCancel = { [weak self] in
                self?.dismiss(outcome: .cancelled)
            }

            panel.contentView = view
            panel.orderFrontRegardless()
            panels[display.displayID] = panel
            views[display.displayID] = view
        }

        if let keyPanel = (pillDisplayID.flatMap { panels[$0] }) ?? panels.values.first {
            keyPanel.makeKey()
            keyPanel.makeFirstResponder(keyPanel.contentView)
            if let cv = keyPanel.contentView {
                keyPanel.invalidateCursorRects(for: cv)
            }
        }

        installSafetyObservers()
        watchdog.start()

        let showMs = (CFAbsoluteTimeGetCurrent() - showStart) * 1000.0
        fputs(String(format: "[SnippingTool] Overlay presented (%d panel(s)) in %.1f ms\n", panels.count, showMs), stderr)
    }

    private func switchMode(to newMode: CaptureMode) {
        pillState.mode = newMode
        for view in views.values {
            view.setMode(newMode)
        }
        onModeChanged?(newMode)
    }

    func dismiss(outcome: OverlayOutcome? = .cancelled) {
        watchdog.stop()
        removeSafetyObservers()

        let panelsToClose = Array(panels.values)
        panels.removeAll()
        views.removeAll()
        for panel in panelsToClose {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }

        // Release full-display frozen buffers immediately.
        activeSnapshot = nil
        onModeChanged = nil

        if let outcome, let cb = completion {
            completion = nil
            cb(outcome)
        } else {
            completion = nil
        }
    }

    private func handleSelection(_ result: OverlaySelectionResult) {
        switch result {
        case .rectangle(let geometry, let localRect):
            guard let frozenFrame = activeSnapshot?.framesByDisplayID[geometry.displayID] else {
                dismiss(outcome: .cancelled)
                return
            }
            let pixelRect = geometry.displayPixelRect(fromLocalFlippedRect: localRect)
            guard let cropped = ImageEncoder.cropAndConvertToSRGB(frozenFrame.image, pixelRect: pixelRect) else {
                dismiss(outcome: .cancelled)
                return
            }
            dismiss(outcome: .captured(image: cropped, scaleFactor: geometry.scaleFactor, mode: .rectangle, displayGeometry: geometry, localRect: localRect))

        case .scrolling(let geometry, let localRect):
            guard let frozenFrame = activeSnapshot?.framesByDisplayID[geometry.displayID] else {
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
            guard let frozenFrame = activeSnapshot?.framesByDisplayID[geometry.displayID] else {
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
            guard let frozenFrame = activeSnapshot?.framesByDisplayID[geometry.displayID] else {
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
            dismiss(outcome: .captured(image: clipped, scaleFactor: geometry.scaleFactor, mode: .freeform, displayGeometry: geometry, localRect: nil))

        case .window(let geometry, let candidate, let requestIsolated):
            guard let frozenFrame = activeSnapshot?.framesByDisplayID[geometry.displayID] else {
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
            guard let frozenFrame = activeSnapshot?.framesByDisplayID[geometry.displayID],
                  let srgb = ImageEncoder.convertToSRGB(frozenFrame.image)
            else {
                dismiss(outcome: .cancelled)
                return
            }
            dismiss(outcome: .captured(image: srgb, scaleFactor: geometry.scaleFactor, mode: .fullScreen, displayGeometry: geometry, localRect: nil))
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
