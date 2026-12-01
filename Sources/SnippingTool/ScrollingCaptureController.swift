import AppKit
import CoreGraphics
import Foundation
import Observation
import SnipCore
import SwiftUI

@Observable
final class ScrollingHUDState {
    var pixelWidth: Int = 0
    var totalHeight: Int = 0
    var frameCount: Int = 0
}

private struct ScrollingControlHUDView: View {
    let state: ScrollingHUDState
    let onDone: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.up.arrow.down.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text("Scrolling Capture · \(state.pixelWidth) × \(state.totalHeight) px")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Scroll down smoothly in the framed area (\(state.frameCount) stitched)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.75))
            }

            Button("Done", action: onDone)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
            .buttonStyle(.plain)
            .help("Cancel Scrolling Capture")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.92)))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
        )
    }
}

private final class ClickThroughFrameView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let border = CAShapeLayer()
        border.frame = bounds
        border.path = CGPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5), transform: nil)
        border.fillColor = NSColor.clear.cgColor
        border.strokeColor = NSColor.controlAccentColor.cgColor
        border.lineWidth = 2.5
        border.lineDashPattern = [7, 5]
        layer?.addSublayer(border)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
}

private final class NonActivatingScrollHUDPanel: NSPanel {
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
        animationBehavior = .none
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Manual Scrolling Capture controller: frames the chosen screen region with a click-through border
/// so the user scrolls freely (zero Accessibility permissions needed) while ScreenCaptureKit samples
/// and stitches overlapping vertical strips via `SnipCore.ScrollStitcher`.
final class ScrollingCaptureController {
    private let captureEngine: CaptureEngine
    private let hudState = ScrollingHUDState()
    private var framePanel: NSPanel?
    private var hudPanel: NonActivatingScrollHUDPanel?
    private var pollTask: Task<Void, Never>?
    private var stitcher: ScrollStitcher?
    private var targetDisplay: DisplayGeometry?
    private var onComplete: ((CGImage?, DisplayGeometry?) -> Void)?

    var isCapturing: Bool { pollTask != nil }

    init(captureEngine: CaptureEngine) {
        self.captureEngine = captureEngine
    }

    func start(
        display: DisplayGeometry,
        localFlippedRect: CGRect,
        initialCrop: CGImage,
        onComplete: @escaping (CGImage?, DisplayGeometry?) -> Void
    ) {
        cancel()

        self.targetDisplay = display
        self.onComplete = onComplete

        let stitcher = ScrollStitcher()
        let first = stitcher.appendFrame(initialCrop)
        self.stitcher = stitcher
        hudState.pixelWidth = initialCrop.width
        hudState.totalHeight = first.totalHeight
        hudState.frameCount = stitcher.stitchedFrameCount

        // Convert local flipped rect on `display` to AppKitGlobal coordinates for framing.
        let appKitRect = CGRect(
            x: display.appKitFrame.rect.minX + localFlippedRect.minX,
            y: display.appKitFrame.rect.maxY - localFlippedRect.maxY,
            width: localFlippedRect.width,
            height: localFlippedRect.height
        )
        showRegionFrame(appKitRect: appKitRect)
        showHUD(anchoredTo: appKitRect, on: display)

        let pixelRect = display.displayPixelRect(fromLocalFlippedRect: localFlippedRect)
        let displayID = display.displayID

        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, !Task.isCancelled else { return }
                do {
                    let snapshot = try await self.captureEngine.captureAllDisplays(excludingOwnApp: true)
                    guard let frozen = snapshot.framesByDisplayID[displayID],
                          let cropped = ImageEncoder.cropAndConvertToSRGB(frozen.image, pixelRect: pixelRect)
                    else { continue }
                    let res = self.stitcher?.appendFrame(cropped)
                    if let res, res.appendedNewRows > 0 {
                        self.hudState.totalHeight = res.totalHeight
                        self.hudState.frameCount = self.stitcher?.stitchedFrameCount ?? 1
                    }
                } catch {
                    // Continue polling gracefully on transient frame capture errors.
                }
            }
        }
    }

    func finish() {
        pollTask?.cancel()
        pollTask = nil
        let result = stitcher?.makeStitchedImage()
        let display = targetDisplay
        let cb = onComplete
        cleanup()
        cb?(result, display)
    }

    func cancel() {
        pollTask?.cancel()
        pollTask = nil
        let cb = onComplete
        cleanup()
        cb?(nil, nil)
    }

    private func cleanup() {
        stitcher = nil
        targetDisplay = nil
        onComplete = nil
        if let f = framePanel {
            f.orderOut(nil); f.contentView = nil; f.close(); framePanel = nil
        }
        if let h = hudPanel {
            h.orderOut(nil); h.contentView = nil; h.close(); hudPanel = nil
        }
    }

    private func showRegionFrame(appKitRect: CGRect) {
        let expanded = appKitRect.insetBy(dx: -3, dy: -3)
        let p = NSPanel(
            contentRect: expanded,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.contentView = ClickThroughFrameView(frame: CGRect(origin: .zero, size: expanded.size))
        p.setFrame(expanded, display: true)
        p.orderFrontRegardless()
        framePanel = p
    }

    private func showHUD(anchoredTo appKitRect: CGRect, on display: DisplayGeometry) {
        let hosting = NSHostingView(
            rootView: ScrollingControlHUDView(
                state: hudState,
                onDone: { [weak self] in self?.finish() },
                onCancel: { [weak self] in self?.cancel() }
            )
        )
        let size = hosting.fittingSize
        let dFrame = display.appKitFrame.rect
        var x = appKitRect.midX - size.width * 0.5
        x = max(dFrame.minX + 16, min(dFrame.maxX - size.width - 16, x))
        var y = appKitRect.minY - size.height - 14
        if y < dFrame.minY + 48 {
            y = min(dFrame.maxY - display.safeAreaTop - size.height - 14, appKitRect.maxY + 14)
        }
        let p = NonActivatingScrollHUDPanel(contentRect: NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height))
        p.contentView = hosting
        p.orderFrontRegardless()
        hudPanel = p
    }
}
