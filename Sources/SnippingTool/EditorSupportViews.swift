import AppKit
import SnipCore
import SwiftUI

/// Accepts image files and pictures dragged into the editor window.
final class ImageDropView: NSView {
    /// Images in drop order, with the drop location in window coordinates.
    var onDrop: (([(image: CGImage, scale: CGFloat, file: URL?)], NSPoint) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let pasteboard = sender.draggingPasteboard
        let hasImageFile = pasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: ["public.image"]]
        )
        return hasImageFile || pasteboard.availableType(from: [.png, .tiff]) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let images = EditorWindowController.readImages(from: sender.draggingPasteboard)
        guard !images.isEmpty else { return false }
        onDrop?(images, sender.draggingLocation)
        return true
    }
}

/// Stops a popover from opening with its first text field focused, which would swallow tool shortcuts and Delete.
private struct NoInitialFocus: NSViewRepresentable {
    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in _ = self?.window?.makeFirstResponder(nil) }
        }
    }

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Feeds the system color panel into whichever swatch opened it. The panel outlives the popover, so it is
/// driven directly instead of through a SwiftUI `ColorPicker`.
final class ColorPanelBridge: NSObject {
    static let shared = ColorPanelBridge()
    private var onChange: ((SRGBColor) -> Void)?

    func present(_ color: SRGBColor, onChange: @escaping (SRGBColor) -> Void) {
        self.onChange = nil
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.setTarget(nil)
        panel.color = NSColor(cgColor: color.cgColor) ?? .systemRed
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        self.onChange = onChange
        panel.orderFront(nil)
    }

    @objc private func colorChanged(_ sender: NSColorPanel) {
        guard let c = sender.color.usingColorSpace(.sRGB) else { return }
        onChange?(SRGBColor(r: c.redComponent, g: c.greenComponent, b: c.blueComponent))
    }
}

/// Palette grid plus a hex field and the system color panel for anything the palette lacks.
struct ColorSwatchGridView: View {
    /// Identifies this grid's hex field; several can be on screen in one popover.
    let id: String
    let state: EditorWindowState
    let colors: [SRGBColor]
    let selected: SRGBColor?
    let onSelect: (SRGBColor) -> Void

    private let cols = Array(repeating: GridItem(.fixed(24), spacing: 8), count: 6)

    private var isCustom: Bool {
        selected.map { !colors.contains($0) } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: cols, spacing: 8) {
                ForEach(colors, id: \.self) { swatch in
                    let isSelected = (swatch == selected)
                    Button {
                        state.hexDrafts[id] = nil
                        onSelect(swatch)
                    } label: {
                        Circle()
                            .fill(Color(cgColor: swatch.cgColor))
                            .frame(width: 22, height: 22)
                            .overlay(
                                Circle()
                                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.24), lineWidth: isSelected ? 2.5 : 1)
                            )
                            .scaleEffect(isSelected ? 1.08 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(swatch.hexString)
                }
            }
            HStack(spacing: 8) {
                Button {
                    ColorPanelBridge.shared.present(selected ?? .red) { color in
                        state.hexDrafts[id] = nil
                        onSelect(color)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isCustom ? Color(cgColor: selected!.cgColor) : Color.clear)
                            .overlay(Image(systemName: "plus").font(.system(size: 8, weight: .bold)).opacity(isCustom ? 0 : 0.6))
                            .overlay(Circle().strokeBorder(isCustom ? Color.accentColor : Color.primary.opacity(0.24), lineWidth: isCustom ? 2 : 1))
                            .frame(width: 16, height: 16)
                        Text("Custom…").font(.caption)
                    }
                }
                .controlSize(.small)
                TextField("#RRGGBB", text: Binding(
                    get: { state.hexDrafts[id] ?? selected?.hexString ?? "" },
                    set: { text in
                        state.hexDrafts[id] = text
                        let digits = text.trimmingCharacters(in: .whitespaces).drop { $0 == "#" }
                        // Leaving the field re-sends its text; only a different color counts as a change.
                        if digits.count == 6, let color = SRGBColor(hex: text), color.hexString != selected?.hexString {
                            onSelect(color)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
                .frame(width: 82)
            }
        }
        .background(NoInitialFocus())
    }
}

/// Style, order and duplicate controls for the selected annotation.
struct SelectionInspectorView: View {
    let state: EditorWindowState
    let onUpdate: (_ key: String, _ change: @escaping (Annotation) -> Annotation) -> Void
    let onDuplicate: () -> Void
    let onReorder: (_ forward: Bool) -> Void

    private var sizeControl: (label: String, range: ClosedRange<Double>)? {
        switch state.selection {
        case .pen, .shape: return ("Width", 1...20)
        case .highlighter: return ("Width", 6...48)
        case .text: return ("Font size", 8...96)
        case .counter: return ("Size", 8...48)
        case .pixelate: return ("Block size", 4...60)
        case .blur: return ("Strength", 6...60)
        default: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Selected Item")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let selection = state.selection {
                if let color = selection.color {
                    let palette: [SRGBColor] = {
                        if case .highlighter = selection { return SRGBColor.highlighterPalette }
                        return SRGBColor.penPalette
                    }()
                    ColorSwatchGridView(id: "selection", state: state, colors: palette, selected: color) { new in
                        onUpdate("color") { $0.recolored(new) }
                    }
                }

                if case .shape(_, let kind, _, _, let color, _, let fill) = selection, kind == .rectangle || kind == .ellipse {
                    Divider()
                    Toggle("Fill", isOn: Binding(get: { fill != nil }, set: { on in
                        onUpdate("fillToggle") { $0.filled(on ? (state.shapeFillColor ?? color) : nil) }
                    }))
                    .font(.caption)
                    if let fill {
                        ColorSwatchGridView(id: "selectionFill", state: state, colors: SRGBColor.penPalette, selected: fill) { new in
                            onUpdate("fill") { $0.filled(new) }
                        }
                    }
                }

                if case .text(_, _, _, _, _, let background) = selection {
                    Divider()
                    TextBackgroundPicker(id: "selectionBackground", state: state, background: background) { new in
                        onUpdate("background") { $0.withTextBackground(new) }
                    }
                }

                if let sizeControl, let size = selection.sizePx {
                    let scale = Double(max(1, state.scaleFactor))
                    HStack {
                        Text("\(sizeControl.label) \(Int((Double(size) / scale).rounded()))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Slider(value: Binding(
                            get: { min(max(Double(size) / scale, sizeControl.range.lowerBound), sizeControl.range.upperBound) },
                            set: { new in onUpdate("size") { $0.resized(toSizePx: CGFloat(new * scale)) } }
                        ), in: sizeControl.range)
                    }
                }
            }

            Divider()
            HStack(spacing: 6) {
                Button("Duplicate", action: onDuplicate).help("Duplicate (⌘D)")
                Button { onReorder(true) } label: { Image(systemName: "square.2.layers.3d.top.filled") }
                    .help("Bring Forward (⌘])")
                    .accessibilityLabel("Bring Forward")
                Button { onReorder(false) } label: { Image(systemName: "square.2.layers.3d.bottom.filled") }
                    .help("Send Backward (⌘[)")
                    .accessibilityLabel("Send Backward")
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 225)
    }
}

struct TextBackgroundPicker: View {
    let id: String
    let state: EditorWindowState
    let background: TextBackground
    let onChange: (TextBackground) -> Void

    private var choice: Int {
        switch background {
        case .none: return 0
        case .auto: return 1
        case .color: return 2
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Background", selection: Binding(get: { choice }, set: { new in
                switch new {
                case 0: onChange(.none)
                case 1: onChange(.auto)
                default: onChange(.color(state.textBackgroundColor ?? .yellow))
                }
            })) {
                Text("None").tag(0)
                Text("Auto").tag(1)
                Text("Color").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if case .color(let color) = background {
                ColorSwatchGridView(id: id, state: state, colors: SRGBColor.penPalette, selected: color) { onChange(.color($0)) }
            }
        }
    }
}
