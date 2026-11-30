import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import SnipCore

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

/// Flipped display-local overlay view displaying the frozen frame via `layer.contents`
/// with a `CAShapeLayer` even-odd dimming scrim and rectangle selection marquee.
final class OverlayCanvasView: NSView {
    let geometry: DisplayGeometry
    private let imageLayer = CALayer()
    private let scrimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()

    private var dragOrigin: CGPoint?
    private var currentRect: CGRect?
    private var isSpaceRepositioning = false
    private var lastDragPoint: CGPoint = .zero
    private var hideScrimForAlignmentTest: Bool

    var onSelectionComplete: ((DisplayGeometry, CGRect) -> Void)?
    var onCancel: (() -> Void)?

    init(frame: CGRect, frozenFrame: FrozenDisplayFrame, hideScrimForAlignmentTest: Bool = false) {
        self.geometry = frozenFrame.geometry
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
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.95).cgColor
        borderLayer.lineWidth = 1.5
        rootLayer.addSublayer(borderLayer)

        updateScrimAndBorder(selection: nil)
        CATransaction.commit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel?()
            return
        }
        if event.keyCode == 49, dragOrigin != nil { // Space while dragging -> move marquee
            isSpaceRepositioning = true
            return
        }
        super.keyDown(with: event)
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

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        dragOrigin = pt
        lastDragPoint = pt
        currentRect = CGRect(origin: pt, size: .zero)
        isSpaceRepositioning = false
        updateScrimAndBorder(selection: currentRect)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var origin = dragOrigin else { return }
        let pt = convert(event.locationInWindow, from: nil)

        if isSpaceRepositioning, var rect = currentRect {
            let dx = pt.x - lastDragPoint.x
            let dy = pt.y - lastDragPoint.y
            rect.origin.x = max(0, min(bounds.width - rect.width, rect.origin.x + dx))
            rect.origin.y = max(0, min(bounds.height - rect.height, rect.origin.y + dy))
            origin = CGPoint(x: origin.x + dx, y: origin.y + dy)
            dragOrigin = origin
            currentRect = rect
            lastDragPoint = pt
            updateScrimAndBorder(selection: rect)
            return
        }

        let clampedX = max(0, min(bounds.width, pt.x))
        let clampedY = max(0, min(bounds.height, pt.y))
        var dx = clampedX - origin.x
        var dy = clampedY - origin.y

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
        lastDragPoint = pt
        updateScrimAndBorder(selection: rect)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragOrigin = nil
            currentRect = nil
            isSpaceRepositioning = false
        }
        guard let rect = currentRect else {
            onCancel?()
            return
        }
        let pxRect = geometry.displayPixelRect(fromLocalFlippedRect: rect)
        // Accidental clicks (< 4 px) cancel cleanly.
        guard pxRect.rect.width >= 4, pxRect.rect.height >= 4 else {
            onCancel?()
            return
        }
        onSelectionComplete?(geometry, rect)
    }

    private func updateScrimAndBorder(selection: CGRect?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let scrimPath = CGMutablePath()
        scrimPath.addRect(bounds)
        if let selection, !selection.isEmpty {
            scrimPath.addRect(selection)
        }
        scrimLayer.path = scrimPath

        if let selection, !selection.isEmpty, !hideScrimForAlignmentTest {
            borderLayer.path = CGPath(rect: selection.insetBy(dx: -0.5, dy: -0.5), transform: nil)
        } else {
            borderLayer.path = nil
        }

        CATransaction.commit()
    }
}

/// Lockout watchdog: while a `.screenSaver`-level overlay is up, pings the main thread every
/// 0.5 s from a background queue and calls `_exit(1)` if the main thread stops responding for 3 s.
private nonisolated final class OverlayWatchdog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.kmedved.SnippingTool.overlay-watchdog", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var lastHeartbeat: CFAbsoluteTime = 0
    private var isActive = false
    private let timeoutSeconds: Double = 3.0

    func start() {
        lock.lock()
        guard !isActive else {
            lock.unlock()
            return
        }
        isActive = true
        lastHeartbeat = CFAbsoluteTimeGetCurrent()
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
        lock.lock()
        let active = isActive
        let age = CFAbsoluteTimeGetCurrent() - lastHeartbeat
        lock.unlock()

        guard active else { return }
        if age > timeoutSeconds {
            fputs("[SnippingTool] WATCHDOG: Main thread stalled for \(String(format: "%.2f", age))s while overlay active — exiting to prevent lockout.\n", stderr)
            _exit(1)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.isActive {
                self.lastHeartbeat = CFAbsoluteTimeGetCurrent()
            }
            self.lock.unlock()
        }
    }
}

enum OverlayOutcome {
    case captured(image: CGImage, scaleFactor: CGFloat, displayGeometry: DisplayGeometry, localRect: CGRect)
    case cancelled
}

/// Manages one borderless overlay panel per display for a frozen-screen capture session.
final class OverlayController {
    private var panels: [UInt32: OverlayPanel] = [:]
    private var activeSnapshot: FrozenScreenSnapshot?
    private var completion: ((OverlayOutcome) -> Void)?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObserver: NSObjectProtocol?
    private var idleCancelTimer: Timer?
    private let watchdog = OverlayWatchdog()

    var isPresenting: Bool { !panels.isEmpty }

    func present(
        snapshot: FrozenScreenSnapshot,
        hideScrimForAlignmentTest: Bool = false,
        completion: @escaping (OverlayOutcome) -> Void
    ) {
        dismiss(outcome: nil)

        let showStart = CFAbsoluteTimeGetCurrent()
        self.activeSnapshot = snapshot
        self.completion = completion

        let mouseLocation = AppKitGlobalPoint(NSEvent.mouseLocation)
        let cursorDisplayID = snapshot.layout.displayContaining(appKitPoint: mouseLocation)?.displayID
            ?? snapshot.layout.displays.first?.displayID

        for display in snapshot.layout.displays {
            guard let frozenFrame = snapshot.framesByDisplayID[display.displayID] else { continue }
            let panel = OverlayPanel()
            panel.setFrame(display.appKitFrame.rect, display: false)

            let view = OverlayCanvasView(
                frame: CGRect(origin: .zero, size: display.appKitFrame.rect.size),
                frozenFrame: frozenFrame,
                hideScrimForAlignmentTest: hideScrimForAlignmentTest
            )
            view.onSelectionComplete = { [weak self] geom, localRect in
                self?.finishSelection(geometry: geom, localRect: localRect)
            }
            view.onCancel = { [weak self] in
                self?.dismiss(outcome: .cancelled)
            }

            panel.contentView = view
            panel.orderFrontRegardless()
            panels[display.displayID] = panel
        }

        if let cursorDisplayID, let keyPanel = panels[cursorDisplayID] {
            keyPanel.makeKey()
            keyPanel.makeFirstResponder(keyPanel.contentView)
            keyPanel.invalidateCursorRects(for: keyPanel.contentView!)
        }

        installSafetyObservers()
        watchdog.start()

        let showMs = (CFAbsoluteTimeGetCurrent() - showStart) * 1000.0
        fputs(String(format: "[SnippingTool] Overlay presented (%d panel(s)) in %.1f ms\n", panels.count, showMs), stderr)
    }

    func dismiss(outcome: OverlayOutcome? = .cancelled) {
        watchdog.stop()
        removeSafetyObservers()

        let panelsToClose = Array(panels.values)
        panels.removeAll()
        for panel in panelsToClose {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }

        // Release full-display frozen buffers immediately.
        activeSnapshot = nil

        if let outcome, let cb = completion {
            completion = nil
            cb(outcome)
        } else {
            completion = nil
        }
    }

    private func finishSelection(geometry: DisplayGeometry, localRect: CGRect) {
        guard let frozenFrame = activeSnapshot?.framesByDisplayID[geometry.displayID] else {
            dismiss(outcome: .cancelled)
            return
        }
        let pixelRect = geometry.displayPixelRect(fromLocalFlippedRect: localRect)
        guard let croppedSRGB = ImageEncoder.cropAndConvertToSRGB(frozenFrame.image, pixelRect: pixelRect) else {
            dismiss(outcome: .cancelled)
            return
        }
        dismiss(outcome: .captured(
            image: croppedSRGB,
            scaleFactor: geometry.scaleFactor,
            displayGeometry: geometry,
            localRect: localRect
        ))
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

        // Auto-cancel if left idle for 5 minutes.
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
