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
    private var activePromiseDelegate: PNGFilePromiseDelegate?

    var onClick: (() -> Void)?

    init(frame: CGRect, document: SnipDocument, filename: String) {
        self.document = document
        self.filename = filename
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 1).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        layer?.borderWidth = 1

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
        activePromiseDelegate = delegate

        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
        let dragItem = NSDraggingItem(pasteboardWriter: provider)
        let previewImage = NSImage(cgImage: document.baseImage, size: bounds.size)
        dragItem.setDraggingFrame(bounds, contents: previewImage)
        beginDraggingSession(with: [dragItem], event: event, source: self)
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
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ToastContainerView: NSView {
    var onHoverChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.94).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 1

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

/// Shows a non-activating bottom-right floating thumbnail toast after a hotkey snip.
/// Click opens the Editor; drag drops the PNG directly into Slack, Mail, or Finder.
final class ThumbnailToastController {
    private var panel: ToastPanel?
    private var dismissTask: Task<Void, Never>?
    private var isHovered = false
    private let dismissDelaySeconds: Double = 6.0

    func show(
        document: SnipDocument,
        copiedToClipboard: Bool,
        copiedAt1x: Bool,
        displayGeometry: DisplayGeometry?,
        onOpenEditor: @escaping () -> Void,
        onCopy1x: @escaping () -> Void,
        onSaveAs: @escaping () -> Void
    ) {
        dismiss()

        let toastW: CGFloat = 296
        let toastH: CGFloat = 216

        let container = ToastContainerView(frame: NSRect(x: 0, y: 0, width: toastW, height: toastH))
        container.onHoverChanged = { [weak self] hovering in
            self?.isHovered = hovering
            if hovering {
                self?.dismissTask?.cancel()
                self?.dismissTask = nil
            } else {
                self?.scheduleDismiss(after: 3.0)
            }
        }

        // Top bar: status title + dismiss button
        let statusTitle: String
        if copiedToClipboard {
            statusTitle = copiedAt1x ? "Copied (1×) · Click to edit" : "Copied · Click to edit"
        } else {
            statusTitle = "Captured · Click to edit"
        }

        let titleField = NSTextField(labelWithString: statusTitle)
        titleField.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleField.textColor = .white
        titleField.frame = NSRect(x: 12, y: toastH - 28, width: toastW - 44, height: 18)
        container.addSubview(titleField)

        let closeBtn = NSButton(frame: NSRect(x: toastW - 28, y: toastH - 30, width: 20, height: 20))
        closeBtn.isBordered = false
        closeBtn.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Dismiss")
        closeBtn.contentTintColor = NSColor.white.withAlphaComponent(0.65)
        let closeAction = ClosureAction { [weak self] in self?.dismiss() }
        closeBtn.target = closeAction
        closeBtn.action = #selector(ClosureAction.invoke)
        objc_setAssociatedObject(closeBtn, "action", closeAction, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        container.addSubview(closeBtn)

        // Draggable / clickable thumbnail preview
        let thumbFrame = NSRect(x: 12, y: 42, width: toastW - 24, height: toastH - 76)
        let filename = AutoSaveStore.makeTimestampFilename(for: document.createdAt, ext: "png")
        let thumb = DraggableThumbnailView(frame: thumbFrame, document: document, filename: filename)
        thumb.onClick = { [weak self] in
            self?.dismiss()
            onOpenEditor()
        }
        container.addSubview(thumb)

        // Bottom metadata + quick actions
        let dimsLabel = NSTextField(labelWithString: "\(document.baseImage.width)×\(document.baseImage.height)")
        dimsLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        dimsLabel.textColor = NSColor.white.withAlphaComponent(0.68)
        dimsLabel.frame = NSRect(x: 12, y: 12, width: 110, height: 18)
        container.addSubview(dimsLabel)

        let editBtn = makeToastButton(title: "Edit", frame: NSRect(x: toastW - 180, y: 8, width: 48, height: 24)) { [weak self] in
            self?.dismiss()
            onOpenEditor()
        }
        let copy1xBtn = makeToastButton(title: "1×", frame: NSRect(x: toastW - 126, y: 8, width: 42, height: 24)) {
            onCopy1x()
            titleField.stringValue = "Copied at 1×!"
        }
        copy1xBtn.toolTip = "Copy downscaled 1× PNG for Slack / Web / Docs"

        let saveBtn = makeToastButton(title: "Save…", frame: NSRect(x: toastW - 78, y: 8, width: 66, height: 24)) { [weak self] in
            self?.dismiss()
            onSaveAs()
        }
        container.addSubview(editBtn)
        container.addSubview(copy1xBtn)
        container.addSubview(saveBtn)

        // Position bottom-right on the snip's screen (above Dock / safe margin).
        let targetScreen: NSScreen?
        if let geom = displayGeometry {
            targetScreen = NSScreen.screens.first { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == geom.displayID
            } ?? NSScreen.screens.first
        } else {
            targetScreen = NSScreen.screens.first
        }

        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = NSPoint(x: visible.maxX - toastW - 18, y: visible.minY + 18)

        let p = ToastPanel(contentRect: NSRect(origin: origin, size: NSSize(width: toastW, height: toastH)))
        p.contentView = container
        p.orderFrontRegardless()
        panel = p

        scheduleDismiss(after: dismissDelaySeconds)
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        isHovered = false
        if let p = panel {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
            panel = nil
        }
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

    private func makeToastButton(title: String, frame: NSRect, handler: @escaping () -> Void) -> NSButton {
        let btn = NSButton(title: title, target: nil, action: nil)
        btn.frame = frame
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.font = NSFont.systemFont(ofSize: 11, weight: .medium)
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
