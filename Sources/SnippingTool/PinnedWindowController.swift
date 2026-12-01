import AppKit
import CoreGraphics
import Foundation
import SnipCore
import UniformTypeIdentifiers

private final class PinnedImagePanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        allowsToolTipsWhenApplicationIsInactive = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class PinnedContentView: NSView, NSDraggingSource {
    private let image: CGImage
    private let scaleFactor: CGFloat
    private let createdAt: Date
    private let imageView = NSImageView()
    private let toolbarContainer = NSVisualEffectView()
    private let opacityButton = NSButton()
    private var activePromises: [ObjectIdentifier: PNGFilePromiseDelegate] = [:]
    private var isSemiTransparent = false

    override var acceptsFirstResponder: Bool { true }

    var onCopy: ((Bool) -> Void)?
    var onEdit: (() -> Void)?
    var onClose: (() -> Void)?
    var onScaleTo: ((CGFloat) -> Void)?
    var onOpacityToggle: ((Bool) -> Void)?

    init(frame: NSRect, image: CGImage, scaleFactor: CGFloat, createdAt: Date) {
        self.image = image
        self.scaleFactor = scaleFactor
        self.createdAt = createdAt
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        layer?.borderWidth = 1

        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleAxesIndependently
        imageView.image = NSImage(
            cgImage: image,
            size: NSSize(width: CGFloat(image.width) / scaleFactor, height: CGFloat(image.height) / scaleFactor)
        )
        addSubview(imageView)

        setupHoverToolbar()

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

    private func setupHoverToolbar() {
        toolbarContainer.material = .hudWindow
        toolbarContainer.blendingMode = .withinWindow
        toolbarContainer.state = .active
        toolbarContainer.wantsLayer = true
        toolbarContainer.layer?.cornerRadius = 8
        toolbarContainer.layer?.masksToBounds = true
        toolbarContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        toolbarContainer.layer?.borderWidth = 0.75
        toolbarContainer.alphaValue = 0

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false

        configureIconButton(opacityButton, symbol: "circle.lefthalf.filled", tooltip: "Toggle 50% opacity") { [weak self] in
            guard let self else { return }
            self.isSemiTransparent.toggle()
            self.onOpacityToggle?(self.isSemiTransparent)
        }
        let copyBtn = NSButton()
        configureIconButton(copyBtn, symbol: "doc.on.doc", tooltip: "Copy PNG") { [weak self] in
            self?.onCopy?(false)
        }
        let editBtn = NSButton()
        configureIconButton(editBtn, symbol: "pencil", tooltip: "Open in Editor") { [weak self] in
            self?.onEdit?()
        }
        let closeBtn = NSButton()
        configureIconButton(closeBtn, symbol: "xmark", tooltip: "Close Pin") { [weak self] in
            self?.onClose?()
        }

        stack.addArrangedSubview(opacityButton)
        stack.addArrangedSubview(copyBtn)
        stack.addArrangedSubview(editBtn)
        stack.addArrangedSubview(closeBtn)

        toolbarContainer.addSubview(stack)
        toolbarContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toolbarContainer)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: toolbarContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: toolbarContainer.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor),

            toolbarContainer.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            toolbarContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    private func configureIconButton(_ btn: NSButton, symbol: String, tooltip: String, action: @escaping () -> Void) {
        btn.isBordered = false
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        btn.contentTintColor = .white
        btn.toolTip = tooltip
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 22),
            btn.heightAnchor.constraint(equalToConstant: 22),
        ])
        let wrapper = ClosureAction(action)
        btn.target = wrapper
        btn.action = #selector(ClosureAction.invoke)
        objc_setAssociatedObject(btn, "action", wrapper, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    override func mouseEntered(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            toolbarContainer.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            toolbarContainer.animator().alphaValue = 0
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        // Hold Option + drag to drag out PNG file directly into Slack/Mail/Finder; plain drag moves the pin window.
        if event.modifierFlags.contains(.option) {
            let filename = AutoSaveStore.makeTimestampFilename(for: createdAt, ext: "png")
            let delegate = PNGFilePromiseDelegate(image: image, scaleFactor: scaleFactor, suggestedFilename: filename)
            let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
            let item = NSDraggingItem(pasteboardWriter: provider)
            item.setDraggingFrame(bounds, contents: imageView.image)
            let session = beginDraggingSession(with: [item], event: event, source: self)
            activePromises[ObjectIdentifier(session)] = delegate
            return
        }
        // Explicitly initiate window drag since the full-bleed NSImageView overrides mouseDownCanMoveWindow.
        window?.performDrag(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        addMenuItem(menu, title: "Copy PNG", action: { [weak self] in self?.onCopy?(false) })
        addMenuItem(menu, title: "Copy at 1× Scale", action: { [weak self] in self?.onCopy?(true) })
        addMenuItem(menu, title: "Open in Editor", action: { [weak self] in self?.onEdit?() })
        menu.addItem(.separator())
        addMenuItem(menu, title: isSemiTransparent ? "Opaque (100%)" : "Semi-Transparent (50%)", action: { [weak self] in
            guard let self else { return }
            self.isSemiTransparent.toggle()
            self.onOpacityToggle?(self.isSemiTransparent)
        })
        addMenuItem(menu, title: "Scale 50%", action: { [weak self] in self?.onScaleTo?(0.5) })
        addMenuItem(menu, title: "Scale 100%", action: { [weak self] in self?.onScaleTo?(1.0) })
        addMenuItem(menu, title: "Scale 200%", action: { [weak self] in self?.onScaleTo?(2.0) })
        menu.addItem(.separator())
        addMenuItem(menu, title: "Close Pin", action: { [weak self] in self?.onClose?() })
        return menu
    }

    private func addMenuItem(_ menu: NSMenu, title: String, action: @escaping () -> Void) {
        let item = NSMenuItem(title: title, action: #selector(ClosureAction.invoke), keyEquivalent: "")
        let wrapper = ClosureAction(action)
        item.target = wrapper
        objc_setAssociatedObject(item, "action", wrapper, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        menu.addItem(item)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape closes focused pin
            onClose?()
            return
        }
        super.keyDown(with: event)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let key = ObjectIdentifier(session)
        // Keep delegate alive briefly for asynchronous file-promise delivery after drop, then release.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.activePromises.removeValue(forKey: key)
        }
    }
}

/// Manages one or more always-on-top floating pinned snip windows (Shottr Pin to Screen).
final class PinnedWindowManager {
    private var panels: [ObjectIdentifier: PinnedImagePanel] = [:]

    func pin(
        image: CGImage,
        scaleFactor: CGFloat,
        createdAt: Date = Date(),
        onCopy: @escaping (CGImage, CGFloat, Bool) -> Void,
        onEdit: @escaping (SnipDocument) -> Void
    ) {
        let logicalW = max(120, CGFloat(image.width) / max(1, scaleFactor))
        let logicalH = max(80, CGFloat(image.height) / max(1, scaleFactor))

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let maxW = visible.width * 0.7
        let maxH = visible.height * 0.7
        let fit = min(1.0, min(maxW / logicalW, maxH / logicalH))
        let w = (logicalW * fit).rounded()
        let h = (logicalH * fit).rounded()

        let offset = CGFloat(panels.count % 6) * 24.0
        let origin = NSPoint(
            x: visible.midX - w * 0.5 + offset,
            y: visible.midY - h * 0.5 - offset
        )
        let panel = PinnedImagePanel(contentRect: NSRect(origin: origin, size: NSSize(width: w, height: h)))
        panel.contentAspectRatio = NSSize(width: logicalW, height: logicalH)
        panel.minSize = NSSize(width: max(80, logicalW * 0.2), height: max(60, logicalH * 0.2))

        let panelID = ObjectIdentifier(panel)
        let view = PinnedContentView(
            frame: NSRect(origin: .zero, size: NSSize(width: w, height: h)),
            image: image,
            scaleFactor: scaleFactor,
            createdAt: createdAt
        )
        view.onCopy = { downscale1x in
            onCopy(image, scaleFactor, downscale1x)
        }
        view.onEdit = { [weak self] in
            self?.close(panelID: panelID)
            let doc = SnipDocument(baseImage: image, scaleFactor: scaleFactor, captureMode: .rectangle, createdAt: createdAt)
            onEdit(doc)
        }
        view.onClose = { [weak self] in
            self?.close(panelID: panelID)
        }
        view.onOpacityToggle = { [weak panel] semi in
            panel?.alphaValue = semi ? 0.50 : 1.0
        }
        view.onScaleTo = { [weak panel] factor in
            guard let panel else { return }
            let newSize = NSSize(width: (logicalW * factor).rounded(), height: (logicalH * factor).rounded())
            var frame = panel.frame
            frame.origin.y += frame.height - newSize.height
            frame.size = newSize
            panel.setFrame(frame, display: true, animate: true)
        }

        panel.contentView = view
        panel.initialFirstResponder = view
        panel.makeFirstResponder(view)
        panel.orderFrontRegardless()
        panels[panelID] = panel
    }

    func closeAll() {
        for p in panels.values {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
        }
        panels.removeAll()
    }

    private func close(panelID: ObjectIdentifier) {
        if let p = panels.removeValue(forKey: panelID) {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
        }
    }
}
