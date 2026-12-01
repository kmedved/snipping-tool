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

struct OverlayModePillView: View {
    let state: OverlayModePillState
    let onSelectMode: (CaptureMode) -> Void
    let onCancel: () -> Void

    private struct ModeItem: Identifiable {
        let mode: CaptureMode
        let symbol: String
        let tooltip: String
        let shortcut: String
        var id: String { mode.rawValue }
    }

    private let items: [ModeItem] = [
        ModeItem(mode: .rectangle, symbol: "rectangle.dashed", tooltip: "Rectangle Snip (1)", shortcut: "1"),
        ModeItem(mode: .freeform, symbol: "lasso", tooltip: "Freeform Snip (2)", shortcut: "2"),
        ModeItem(mode: .window, symbol: "macwindow", tooltip: "Window Snip (3) — ⌥-click for clean window", shortcut: "3"),
        ModeItem(mode: .fullScreen, symbol: "rectangle.inset.filled", tooltip: "Full Screen Snip (4)", shortcut: "4"),
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let isSelected = state.mode == item.mode
                Button {
                    onSelectMode(item.mode)
                } label: {
                    Image(systemName: item.symbol)
                        .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.76))
                        .frame(width: 36, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? Color.accentColor : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.tooltip)
            }

            Divider()
                .frame(height: 18)
                .background(Color.white.opacity(0.2))
                .padding(.horizontal, 4)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                    .frame(width: 30, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel (Esc)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.88)))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }
}
