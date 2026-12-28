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

/// Actions for a selection that is being adjusted before capture.
struct OverlayAdjustBarView: View {
    let onAction: (SnipAction) -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            button("Capture", symbol: "checkmark", help: "Capture (Return) · arrows move, ⌥ arrows resize, ⇧ by 10", prominent: true) { onAction(.standard) }
            Divider().frame(height: 18).overlay(Color.white.opacity(0.18)).padding(.horizontal, 3)
            button("Copy", symbol: "doc.on.doc", help: "Copy only (⌘C)") { onAction(.copy) }
            button("Save", symbol: "square.and.arrow.down", help: "Save only (⌘S)") { onAction(.save) }
            button("Edit", symbol: "pencil", help: "Open in Editor (⌘E)") { onAction(.edit) }
            button("Pin", symbol: "pin", help: "Pin to Screen (⌘P)") { onAction(.pin) }
            button("Text", symbol: "text.viewfinder", help: "Copy Text or QR Code (⌘T)") { onAction(.text) }
            Divider().frame(height: 18).overlay(Color.white.opacity(0.18)).padding(.horizontal, 3)
            button(nil, symbol: "xmark", help: "Cancel (Esc)", action: onCancel)
        }
        .padding(.horizontal, 7)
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
    }

    private func button(
        _ title: String?,
        symbol: String,
        help: String,
        prominent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                if let title { Text(title).font(.system(size: 12, weight: .medium)) }
            }
            .foregroundStyle(.white.opacity(0.94))
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(prominent ? Color.accentColor : Color.white.opacity(0.001))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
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
        ModeItem(mode: .rectangle, symbol: "rectangle.dashed", tooltip: "Rectangle Snip (1) · Release with ⌃ held to adjust first"),
        ModeItem(mode: .freeform, symbol: "lasso", tooltip: "Freeform Snip (2)"),
        ModeItem(mode: .window, symbol: "macwindow", tooltip: "Window Snip (3) · ⌥-click for isolated window"),
        ModeItem(mode: .fullScreen, symbol: "rectangle.inset.filled", tooltip: "Full Screen Snip (4)"),
    ]

    private let extraItems: [ModeItem] = [
        ModeItem(mode: .scrolling, symbol: "arrow.up.arrow.down", tooltip: "Scrolling Capture (5)"),
        ModeItem(mode: .ocrQR, symbol: "text.viewfinder", tooltip: "Instant OCR / QR Scan (6)"),
    ]

    private var modeHintText: String {
        switch state.mode {
        case .rectangle: return "Drag an area or click a window · hold ⌃ to adjust · R last area · M magnifier · G guides · C color"
        case .freeform: return "Freeform lasso · Drag around area · Esc"
        case .window: return "Window · Click to capture · ⌥-click: isolated · Esc"
        case .fullScreen: return "Full Screen · Click display to capture · Esc"
        case .scrolling: return "Scrolling · Drag region, then scroll down · Esc"
        case .ocrQR: return "OCR / QR · Drag over text or QR code · Esc"
        }
    }

    var body: some View {
        VStack(spacing: 5) {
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

            Text(modeHintText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 0.72)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                )
        }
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
