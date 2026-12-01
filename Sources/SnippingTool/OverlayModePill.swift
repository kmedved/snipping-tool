import AppKit
import Observation
import SnipCore
import SwiftUI

@Observable
final class OverlayModePillState {
    var mode: CaptureMode
    var isolatedHint: Bool

    init(mode: CaptureMode, isolatedHint: Bool = false) {
        self.mode = mode
        self.isolatedHint = isolatedHint
    }
}

private struct VisualEffectBlurBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .withinWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Faithful Windows 11 floating top capture bar: calm frosted capsule with mode icons & close.
struct OverlayModePillView: View {
    let state: OverlayModePillState
    let onSelectMode: (CaptureMode) -> Void
    let onCancel: () -> Void

    private struct ModeItem: Identifiable {
        let mode: CaptureMode
        let symbol: String
        let tooltip: String
        var id: String { mode.rawValue }
    }

    private let primaryItems: [ModeItem] = [
        ModeItem(mode: .rectangle, symbol: "rectangle.dashed", tooltip: "Rectangle Snip (1) · Hold ⌥ for zoom loupe"),
        ModeItem(mode: .freeform, symbol: "lasso", tooltip: "Freeform Snip (2)"),
        ModeItem(mode: .window, symbol: "macwindow", tooltip: "Window Snip (3) · ⌥-click for isolated window"),
        ModeItem(mode: .fullScreen, symbol: "rectangle.inset.filled", tooltip: "Full Screen Snip (4)"),
    ]

    private let extraItems: [ModeItem] = [
        ModeItem(mode: .scrolling, symbol: "arrow.up.arrow.down", tooltip: "Scrolling Capture (5)"),
        ModeItem(mode: .ocrQR, symbol: "text.viewfinder", tooltip: "Instant OCR / QR Scan (6)"),
    ]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(primaryItems) { item in
                modeButton(item)
            }

            Divider()
                .frame(height: 18)
                .overlay(Color.white.opacity(0.18))
                .padding(.horizontal, 4)

            ForEach(extraItems) { item in
                modeButton(item)
            }

            Divider()
                .frame(height: 18)
                .overlay(Color.white.opacity(0.18))
                .padding(.horizontal, 4)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel (Esc)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            ZStack {
                VisualEffectBlurBackground()
                Color(nsColor: NSColor(calibratedWhite: 0.12, alpha: 0.48))
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.38), radius: 18, y: 6)
    }

    private func modeButton(_ item: ModeItem) -> some View {
        let isSelected = state.mode == item.mode
        return Button {
            onSelectMode(item.mode)
        } label: {
            Image(systemName: item.symbol)
                .font(.system(size: 14.5, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .white : .white.opacity(0.82))
                .frame(width: 36, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isSelected ? Color.accentColor : Color.white.opacity(0.001))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.tooltip)
    }
}
