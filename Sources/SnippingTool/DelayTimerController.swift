import AppKit
import Foundation
import Observation
import SwiftUI

@Observable
final class DelayCountdownState {
    var remainingSeconds: Int = 0
    var hotkeyLabel: String = "⌘⇧2"
}

private struct DelayCountdownHUDView: View {
    let state: DelayCountdownState
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "timer")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 1) {
                Text("Snipping in \(state.remainingSeconds)s…")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Press \(state.hotkeyLabel) to cancel")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.72))
            }

            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help("Cancel delayed snip")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 0.90)))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                )
        )
    }
}

private final class NonActivatingCountdownPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 210, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Stay below popup-menu level so staged menus/dropdowns cover this pill naturally.
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        allowsToolTipsWhenApplicationIsInactive = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Manages delayed capture countdowns (3s / 5s / 10s) without stealing focus or hijacking Esc.
final class DelayTimerController {
    private var countdownTask: Task<Void, Never>?
    private var panel: NonActivatingCountdownPanel?
    private let state = DelayCountdownState()
    private var activityToken: NSObjectProtocol?

    var isRunning: Bool { countdownTask != nil }

    func start(
        seconds: Int,
        hotkeyLabel: String,
        onTick: @escaping (Int) -> Void,
        onCancel: @escaping () -> Void,
        onComplete: @escaping () -> Void
    ) {
        cancel(invokeCallback: false)
        guard seconds > 0 else {
            onComplete()
            return
        }

        state.remainingSeconds = seconds
        state.hotkeyLabel = hotkeyLabel
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated,
            reason: "Snipping Tool delay countdown"
        )

        showPanel { [weak self] in
            self?.cancel(invokeCallback: true)
            onCancel()
        }

        countdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for remaining in stride(from: seconds, through: 1, by: -1) {
                if Task.isCancelled { return }
                self.state.remainingSeconds = remaining
                onTick(remaining)
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
            if Task.isCancelled { return }
            self.countdownTask = nil
            self.cleanupUI()
            onTick(0)
            onComplete()
        }
    }

    func cancel(invokeCallback: Bool = false) {
        countdownTask?.cancel()
        countdownTask = nil
        cleanupUI()
        _ = invokeCallback
    }

    private func showPanel(onCancel: @escaping () -> Void) {
        let p = NonActivatingCountdownPanel()
        let hosting = NSHostingView(
            rootView: DelayCountdownHUDView(state: state, onCancel: onCancel)
        )
        let fitting = hosting.fittingSize
        p.contentView = hosting

        // Place in top-right corner of the cursor's screen, safely below menu bar & away from cursor.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.screens.first
        if let screen {
            let visible = screen.visibleFrame
            let x = visible.maxX - fitting.width - 18
            let y = visible.maxY - fitting.height - 18
            p.setFrame(NSRect(x: x, y: y, width: fitting.width, height: fitting.height), display: true)
        }
        p.orderFrontRegardless()
        panel = p
    }

    private func cleanupUI() {
        if let p = panel {
            p.orderOut(nil)
            p.contentView = nil
            p.close()
            panel = nil
        }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }
}
