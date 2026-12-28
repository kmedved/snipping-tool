import AppKit
import CoreGraphics
import Foundation
import SnipCore
import UniformTypeIdentifiers

/// Nonisolated file-promise delegate so AppKit can invoke `writePromise(to:completionHandler:)`
/// on a background OperationQueue safely under Swift 6 `@MainActor` default isolation.
nonisolated final class PNGFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let image: CGImage
    private let scaleFactor: CGFloat
    private let suggestedFilename: String
    private let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.kmedved.SnippingTool.file-promise"
        q.qualityOfService = .userInitiated
        return q
    }()

    init(image: CGImage, scaleFactor: CGFloat, suggestedFilename: String) {
        self.image = image
        self.scaleFactor = scaleFactor
        self.suggestedFilename = suggestedFilename
        super.init()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        suggestedFilename
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        workQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        guard let png = ImageEncoder.encodePNG(image, scaleFactor: scaleFactor) else {
            completionHandler(NSError(domain: "SnippingTool", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"]))
            return
        }
        do {
            try ImageEncoder.writeAtomically(png, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}

/// Interactive thumbnail view inside the floating toast: click opens Editor, drag drops PNG file.
private final class DraggableThumbnailView: NSView, NSDraggingSource {
    private let document: SnipDocument
    private let filename: String
    private var mouseDownPoint: CGPoint?
    private var didStartDrag = false
    private var activePromises: [ObjectIdentifier: PNGFilePromiseDelegate] = [:]

    var onClick: (() -> Void)?

    init(frame: CGRect, document: SnipDocument, filename: String) {
        self.document = document
        self.filename = filename
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.14, alpha: 0.9).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        layer?.borderWidth = 0.75

        let imgView = NSImageView(frame: bounds)
        imgView.autoresizingMask = [.width, .height]
        imgView.imageScaling = .scaleProportionallyUpOrDown
        imgView.image = NSImage(
            cgImage: document.baseImage,
            size: NSSize(
                width: CGFloat(document.baseImage.width) / max(1, document.scaleFactor),
                height: CGFloat(document.baseImage.height) / max(1, document.scaleFactor)
            )
        )
        addSubview(imgView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let start = mouseDownPoint else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dist = hypot(pt.x - start.x, pt.y - start.y)
        guard dist >= 5 else { return }

        didStartDrag = true
        let delegate = PNGFilePromiseDelegate(
            image: document.baseImage,
            scaleFactor: document.scaleFactor,
            suggestedFilename: filename
        )

        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
        let dragItem = NSDraggingItem(pasteboardWriter: provider)
        let previewImage = NSImage(cgImage: document.baseImage, size: bounds.size)
        dragItem.setDraggingFrame(bounds, contents: previewImage)
        let session = beginDraggingSession(with: [dragItem], event: event, source: self)
        activePromises[ObjectIdentifier(session)] = delegate
    }

    override func mouseUp(with event: NSEvent) {
        if !didStartDrag {
            onClick?()
        }
        mouseDownPoint = nil
        didStartDrag = false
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

private final class ToastPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        animationBehavior = .utilityWindow
        isReleasedWhenClosed = false
        allowsToolTipsWhenApplicationIsInactive = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ToastVisualCardView: NSVisualEffectView {
    var onHoverChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 0.75

        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

private final class SubtleIconButton: NSButton {
    private var hoverActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        contentTintColor = NSColor.white.withAlphaComponent(0.88)
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func mouseEntered(with event: NSEvent) {
        hoverActive = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        hoverActive = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

/// Sleek Windows 11-inspired frosted floating notification card for snips and instant OCR/QR banners.
final class ThumbnailToastController {
    private var panel: ToastPanel?
    private var dismissTask: Task<Void, Never>?
    private var isHovered = false
    /// Title of the thumbnail toast on screen; `nil` while a plain banner or nothing is showing.
    private weak var thumbnailTitle: NSTextField?
    private let dismissDelaySeconds: Double = 6.0

    func show(
        document: SnipDocument,
        copiedToClipboard: Bool,
        copiedAt1x: Bool,
        displayGeometry: DisplayGeometry?,
        onOpenEditor: @escaping () -> Void,
        onPin: @escaping () -> Void,
        onCopy1x: @escaping () -> Void,
        onOCR: @escaping () -> Void,
        onSaveAs: @escaping () -> Void,
        onCopyPath: (() -> Void)?,
        onRunCommand: (() -> Void)?
    ) {
        dismiss()

        let toastW: CGFloat = 312
        let toastH: CGFloat = 224

        let card = ToastVisualCardView(frame: NSRect(x: 0, y: 0, width: toastW, height: toastH))
        card.onHoverChanged = { [weak self] hovering in
            self?.isHovered = hovering
            if hovering {
                self?.dismissTask?.cancel()
                self?.dismissTask = nil
            } else {
                self?.scheduleDismiss(after: 3.0)
            }
        }

        // Header: tiny scissors glyph + status + close X
        let badgeIcon = NSImageView(frame: NSRect(x: 12, y: toastH - 28, width: 15, height: 15))
        badgeIcon.image = NSImage(systemSymbolName: "scissors", accessibilityDescription: nil)
        badgeIcon.contentTintColor = .controlAccentColor
        card.addSubview(badgeIcon)

        let statusTitle: String
        if copiedToClipboard {
            statusTitle = copiedAt1x ? "Snip copied at 1×" : "Snip copied to clipboard"
        } else {
            statusTitle = "Snip captured"
        }

        let titleField = NSTextField(labelWithString: statusTitle)
        titleField.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleField.textColor = .white
        titleField.frame = NSRect(x: 32, y: toastH - 29, width: toastW - 64, height: 17)
        card.addSubview(titleField)
        thumbnailTitle = titleField

        let closeBtn = makeIconBtn(symbol: "xmark", tooltip: "Dismiss", frame: NSRect(x: toastW - 30, y: toastH - 32, width: 22, height: 22)) { [weak self] in
            self?.dismiss()
        }
        closeBtn.contentTintColor = NSColor.white.withAlphaComponent(0.65)
        card.addSubview(closeBtn)

        // Draggable / clickable thumbnail preview
        let thumbFrame = NSRect(x: 12, y: 42, width: toastW - 24, height: toastH - 78)
        let filename = AutoSaveStore.makeTimestampFilename(for: document.createdAt, ext: "png")
        let thumb = DraggableThumbnailView(frame: thumbFrame, document: document, filename: filename)
        thumb.onClick = { [weak self] in
            self?.dismiss()
            onOpenEditor()
        }
        card.addSubview(thumb)

        // Subtle footer: dimensions on left + crisp icon-only action strip on right
        let dimsLabel = NSTextField(labelWithString: "\(document.baseImage.width) × \(document.baseImage.height)")
        dimsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        dimsLabel.textColor = NSColor.white.withAlphaComponent(0.60)
        dimsLabel.frame = NSRect(x: 14, y: 12, width: 96, height: 16)
        card.addSubview(dimsLabel)

        var actions: [(String, String, () -> Void)] = [
            ("pencil", "Annotate in Editor", { [weak self] in self?.dismiss(); onOpenEditor() }),
            ("pin", "Pin to Screen", { [weak self] in self?.dismiss(); onPin() }),
            ("1.square", "Copy at 1× Scale (Slack / Web)", { onCopy1x(); titleField.stringValue = "Copied at 1× scale!" }),
            ("text.viewfinder", "Copy Text / Scan QR", { [weak self] in self?.dismiss(); onOCR() }),
            ("square.and.arrow.down", "Save As…", { [weak self] in self?.dismiss(); onSaveAs() }),
        ]

        if let onCopyPath {
            actions.append(("link", "Copy File Path", { onCopyPath(); titleField.stringValue = "File path copied" }))
        }
        if let onRunCommand {
            actions.append(("terminal", "Run Your Command on This Snip", { onRunCommand(); titleField.stringValue = "Running command…" }))
        }

        let step: CGFloat = 28
        var x = toastW - 12 - CGFloat(actions.count) * step
        for (symbol, tip, handler) in actions {
            let btn = makeIconBtn(symbol: symbol, tooltip: tip, frame: NSRect(x: x, y: 8, width: 26, height: 26), handler: handler)
            card.addSubview(btn)
            x += step
        }

        presentCard(card, width: toastW, height: toastH, on: displayGeometry)
        scheduleDismiss(after: dismissDelaySeconds)
    }

    /// Reports a result in the thumbnail toast if it is still up, otherwise as a banner.
    func report(title: String, subtitle: String, symbol: String, displayGeometry: DisplayGeometry?) {
        if panel != nil, let thumbnailTitle {
            thumbnailTitle.stringValue = title
            thumbnailTitle.toolTip = subtitle
            if !isHovered { scheduleDismiss(after: 4.0) }
        } else {
            showBanner(title: title, subtitle: subtitle, symbol: symbol, displayGeometry: displayGeometry)
        }
    }

    /// Shows a compact frosted confirmation toast (used by Instant OCR / QR Capture).
    func showBanner(title: String, subtitle: String, symbol: String, displayGeometry: DisplayGeometry?) {
        dismiss()

        let w: CGFloat = 312
        let h: CGFloat = 68
        let card = ToastVisualCardView(frame: NSRect(x: 0, y: 0, width: w, height: h))

        let icon = NSImageView(frame: NSRect(x: 14, y: 21, width: 24, height: 24))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = .controlAccentColor
        card.addSubview(icon)

        let titleField = NSTextField(labelWithString: title)
        titleField.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleField.textColor = .white
        titleField.frame = NSRect(x: 46, y: 36, width: w - 80, height: 17)
        card.addSubview(titleField)

        let subField = NSTextField(labelWithString: subtitle)
        subField.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subField.textColor = NSColor.white.withAlphaComponent(0.72)
        subField.lineBreakMode = .byTruncatingTail
        subField.frame = NSRect(x: 46, y: 15, width: w - 80, height: 16)
        card.addSubview(subField)

        let closeBtn = makeIconBtn(symbol: "xmark", tooltip: "Dismiss", frame: NSRect(x: w - 30, y: h - 30, width: 22, height: 22)) { [weak self] in
            self?.dismiss()
        }
        card.addSubview(closeBtn)

        presentCard(card, width: w, height: h, on: displayGeometry)
        scheduleDismiss(after: 3.8)
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        isHovered = false
        thumbnailTitle = nil
        if let p = panel {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
            panel = nil
        }
    }

    private func presentCard(_ card: NSView, width: CGFloat, height: CGFloat, on displayGeometry: DisplayGeometry?) {
        let targetScreen: NSScreen?
        if let geom = displayGeometry {
            targetScreen = NSScreen.screens.first { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == geom.displayID
            } ?? NSScreen.screens.first
        } else {
            targetScreen = NSScreen.screens.first
        }

        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = NSPoint(x: visible.maxX - width - 18, y: visible.minY + 18)

        let p = ToastPanel(contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)))
        p.contentView = card
        p.orderFrontRegardless()
        panel = p
    }

    private func scheduleDismiss(after seconds: Double) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard let self, !self.isHovered else { return }
            self.dismiss()
        }
    }

    private func makeIconBtn(symbol: String, tooltip: String, frame: NSRect, handler: @escaping () -> Void) -> SubtleIconButton {
        let btn = SubtleIconButton(frame: frame)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        btn.toolTip = tooltip
        let action = ClosureAction(handler)
        btn.target = action
        btn.action = #selector(ClosureAction.invoke)
        objc_setAssociatedObject(btn, "action", action, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return btn
    }
}

final class ClosureAction: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke() { handler() }
}
