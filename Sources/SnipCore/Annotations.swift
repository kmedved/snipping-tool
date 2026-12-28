import CoreGraphics
import CoreText
import Foundation

public struct SRGBColor: Equatable, Hashable, Codable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = max(0, min(1, r))
        self.g = max(0, min(1, g))
        self.b = max(0, min(1, b))
        self.a = max(0, min(1, a))
    }

    public var cgColor: CGColor {
        CGColor(
            colorSpace: ImageEncoder.sRGBColorSpace,
            components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)]
        )!
    }

    public func scaledRGB(by factor: Double) -> SRGBColor {
        SRGBColor(r: r * factor, g: g * factor, b: b * factor, a: a)
    }

    /// Parses `#RGB`, `#RRGGBB` or `#RRGGBBAA` (leading `#` optional).
    public init?(hex: String) {
        var digits = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if digits.hasPrefix("#") { digits.removeFirst() }
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else { return nil }
        let rgba = digits.count == 8 ? value : (value << 8) | 0xFF
        self.init(
            r: Double((rgba >> 24) & 0xFF) / 255.0,
            g: Double((rgba >> 16) & 0xFF) / 255.0,
            b: Double((rgba >> 8) & 0xFF) / 255.0,
            a: Double(rgba & 0xFF) / 255.0
        )
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    public var luma: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    public static let red = SRGBColor(r: 0.92, g: 0.22, b: 0.20)
    public static let orange = SRGBColor(r: 0.97, g: 0.52, b: 0.12)
    public static let yellow = SRGBColor(r: 1.00, g: 0.86, b: 0.08)
    public static let green = SRGBColor(r: 0.18, g: 0.76, b: 0.34)
    public static let cyan = SRGBColor(r: 0.14, g: 0.78, b: 0.92)
    public static let blue = SRGBColor(r: 0.18, g: 0.48, b: 0.96)
    public static let purple = SRGBColor(r: 0.66, g: 0.32, b: 0.94)
    public static let pink = SRGBColor(r: 0.96, g: 0.30, b: 0.62)
    public static let white = SRGBColor(r: 1.0, g: 1.0, b: 1.0)
    public static let black = SRGBColor(r: 0.0, g: 0.0, b: 0.0)

    public static let penPalette: [SRGBColor] = [
        .red, .orange, .yellow, .green, .cyan, .blue,
        .purple, .pink, .white, SRGBColor(r: 0.55, g: 0.57, b: 0.62), SRGBColor(r: 0.24, g: 0.25, b: 0.28), .black,
    ]
    public static let highlighterPalette: [SRGBColor] = [.yellow, .green, .cyan, .pink, .orange, .purple]
}

public enum BackdropPreset: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case none
    case ocean
    case sunset
    case aurora
    case slate
    case softLight
    case midnight
    case peach
    case forest
    case rose
    case graphite
    case custom

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .ocean: return "Ocean"
        case .sunset: return "Sunset"
        case .aurora: return "Aurora"
        case .slate: return "Slate"
        case .softLight: return "Clean Light"
        case .midnight: return "Midnight"
        case .peach: return "Peach"
        case .forest: return "Forest"
        case .rose: return "Rose"
        case .graphite: return "Graphite"
        case .custom: return "Custom"
        }
    }

    public var gradientColors: (SRGBColor, SRGBColor) {
        switch self {
        case .none: return (.black, .black)
        case .ocean: return (SRGBColor(r: 0.10, g: 0.38, b: 0.88), SRGBColor(r: 0.08, g: 0.66, b: 0.78))
        case .sunset: return (SRGBColor(r: 0.94, g: 0.36, b: 0.34), SRGBColor(r: 0.96, g: 0.66, b: 0.26))
        case .aurora: return (SRGBColor(r: 0.42, g: 0.24, b: 0.86), SRGBColor(r: 0.16, g: 0.68, b: 0.72))
        case .slate: return (SRGBColor(r: 0.16, g: 0.18, b: 0.23), SRGBColor(r: 0.27, g: 0.30, b: 0.38))
        case .softLight: return (SRGBColor(r: 0.92, g: 0.94, b: 0.97), SRGBColor(r: 0.84, g: 0.88, b: 0.94))
        case .midnight: return (SRGBColor(r: 0.05, g: 0.07, b: 0.20), SRGBColor(r: 0.22, g: 0.16, b: 0.46))
        case .peach: return (SRGBColor(r: 1.00, g: 0.80, b: 0.68), SRGBColor(r: 0.98, g: 0.62, b: 0.58))
        case .forest: return (SRGBColor(r: 0.07, g: 0.30, b: 0.24), SRGBColor(r: 0.42, g: 0.66, b: 0.34))
        case .rose: return (SRGBColor(r: 0.86, g: 0.24, b: 0.50), SRGBColor(r: 0.56, g: 0.28, b: 0.82))
        case .graphite: return (SRGBColor(r: 0.09, g: 0.09, b: 0.10), SRGBColor(r: 0.20, g: 0.20, b: 0.22))
        case .custom: return (SRGBColor(r: 0.18, g: 0.48, b: 0.96), SRGBColor(r: 0.66, g: 0.32, b: 0.94))
        }
    }
}

/// A backdrop frame: gradient fill plus the padding, corner and shadow controls.
public struct BackdropStyle: Equatable, Hashable, Codable, Sendable {
    public var preset: BackdropPreset
    /// Gradient stops used when `preset == .custom` (set both to one color for a flat fill).
    public var customStart: SRGBColor
    public var customEnd: SRGBColor
    /// Multiplier on the automatic padding (0 = no padding, 1 = automatic).
    public var padding: Double
    public var cornerRadiusPt: Double
    /// Multiplier on the default drop shadow (0 = none).
    public var shadow: Double

    public init(
        preset: BackdropPreset,
        customStart: SRGBColor = BackdropPreset.custom.gradientColors.0,
        customEnd: SRGBColor = BackdropPreset.custom.gradientColors.1,
        padding: Double = 1,
        cornerRadiusPt: Double = 14,
        shadow: Double = 1
    ) {
        self.preset = preset
        self.customStart = customStart
        self.customEnd = customEnd
        self.padding = padding
        self.cornerRadiusPt = cornerRadiusPt
        self.shadow = shadow
    }

    public static let none = BackdropStyle(preset: .none)
    public static let ocean = BackdropStyle(preset: .ocean)

    public var isVisible: Bool { preset != .none }

    public var gradientColors: (SRGBColor, SRGBColor) {
        preset == .custom ? (customStart, customEnd) : preset.gradientColors
    }
}

/// Fill behind a text annotation.
public enum TextBackground: Equatable, Hashable, Codable, Sendable {
    case none
    /// Translucent dark or light pill picked to contrast with the text color.
    case auto
    case color(SRGBColor)
}

/// Bitmap payload of a pasted or dropped image layer. Compared by identity so undo snapshots stay cheap.
public struct LayerImage: Equatable, Codable, Sendable {
    public let id: UUID
    public let cgImage: CGImage

    public init(id: UUID = UUID(), cgImage: CGImage) {
        self.id = id
        self.cgImage = cgImage
    }

    public static func == (lhs: LayerImage, rhs: LayerImage) -> Bool { lhs.id == rhs.id }

    private enum CodingKeys: String, CodingKey { case id, png }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        let data = try c.decode(Data.self, forKey: .png)
        guard let raw = ImageEncoder.decodeImage(data), let image = ImageEncoder.convertToSRGB(raw) else {
            throw DecodingError.dataCorruptedError(forKey: .png, in: c, debugDescription: "Unreadable image layer")
        }
        cgImage = image
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        guard let png = ImageEncoder.encodePNG(cgImage) else {
            throw EncodingError.invalidValue(id, .init(codingPath: encoder.codingPath, debugDescription: "PNG encode failed"))
        }
        try c.encode(png, forKey: .png)
    }
}

public enum HighlighterBlendMode: String, Codable, Equatable, Hashable, Sendable {
    /// Multiply at 100% on light backgrounds (keeps black text crisp black).
    case multiplyOnLight
    /// Screen at color * 0.38 on dark backgrounds (keeps white text white and syntax hues intact).
    case screenOnDark
}

public enum ShapeKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case arrow
    case line
    case rectangle
    case ellipse
}

public enum ResizeHandle: Equatable, Hashable, Sendable {
    case start
    case end
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
}

/// Non-destructive vector annotation stored in original capture `SnipPixel` coordinates (top-left origin, y-down).
/// Pure value types (`Sendable`, zero `CGPath` references).
public enum Annotation: Identifiable, Equatable, Codable, Sendable {
    case pen(id: UUID, points: [CGPoint], color: SRGBColor, lineWidthPx: CGFloat)
    case highlighter(id: UUID, points: [CGPoint], color: SRGBColor, lineWidthPx: CGFloat, blendMode: HighlighterBlendMode)
    case shape(id: UUID, kind: ShapeKind, start: CGPoint, end: CGPoint, color: SRGBColor, lineWidthPx: CGFloat, fill: SRGBColor?)
    case text(id: UUID, origin: CGPoint, text: String, color: SRGBColor, fontSizePx: CGFloat, background: TextBackground)
    case counter(id: UUID, center: CGPoint, number: Int, color: SRGBColor, radiusPx: CGFloat)
    case pixelate(id: UUID, rect: CGRect, blockSizePx: CGFloat)
    case blur(id: UUID, rect: CGRect, radiusPx: CGFloat)
    case spotlight(id: UUID, rect: CGRect)
    case magnifier(id: UUID, center: CGPoint, radiusPx: CGFloat, zoom: CGFloat)
    case redact(id: UUID, rect: CGRect, color: SRGBColor)
    /// Solid redaction of everything outside `rect`; several of these keep the union of their rects.
    case redactOutside(id: UUID, rect: CGRect, color: SRGBColor)
    /// Pasted or dropped picture, composited onto the capture underneath every other annotation.
    case image(id: UUID, rect: CGRect, image: LayerImage)

    public var id: UUID {
        switch self {
        case .pen(let id, _, _, _): return id
        case .highlighter(let id, _, _, _, _): return id
        case .shape(let id, _, _, _, _, _, _): return id
        case .text(let id, _, _, _, _, _): return id
        case .counter(let id, _, _, _, _): return id
        case .pixelate(let id, _, _): return id
        case .blur(let id, _, _): return id
        case .spotlight(let id, _): return id
        case .magnifier(let id, _, _, _): return id
        case .redact(let id, _, _): return id
        case .redactOutside(let id, _, _): return id
        case .image(let id, _, _): return id
        }
    }

    /// Privacy masks and image layers that must never be accidentally wiped by the ink eraser or "Erase all ink".
    public var isProtectedFromEraser: Bool {
        switch self {
        case .redact, .redactOutside, .pixelate, .blur, .image: return true
        default: return false
        }
    }

    /// Annotations people use to hide what is underneath. A snip containing one is only ever stored flattened.
    public var hidesContent: Bool {
        switch self {
        case .redact, .redactOutside, .pixelate, .blur: return true
        case .shape(_, let kind, _, _, _, _, let fill): return fill != nil && (kind == .rectangle || kind == .ellipse)
        default: return false
        }
    }

    /// Matches `DocumentRenderer`'s visual stacking order (lower values render underneath higher values)
    /// so hit-testing always picks the topmost visible annotation first.
    public var renderLayerOrder: Int {
        switch self {
        case .image: return -1
        case .pixelate, .blur: return 0
        case .highlighter: return 1
        case .spotlight: return 2
        case .pen, .shape, .text, .counter: return 3
        case .redact, .redactOutside: return 4
        case .magnifier: return 5
        }
    }

    public var isHighlighter: Bool {
        if case .highlighter = self { return true }
        return false
    }

    /// Bounds including stroke width and, for arrows, the arrowhead (whose size depends on the document scale).
    public func bounds(scaleFactor: CGFloat) -> CGRect {
        switch self {
        case .pen(_, let points, _, let width), .highlighter(_, let points, _, let width, _):
            guard let first = points.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points.dropFirst() {
                if p.x < minX { minX = p.x }
                if p.x > maxX { maxX = p.x }
                if p.y < minY { minY = p.y }
                if p.y > maxY { maxY = p.y }
            }
            let pad = max(4, width * 0.6)
            return CGRect(x: minX - pad, y: minY - pad, width: (maxX - minX) + pad * 2, height: (maxY - minY) + pad * 2)

        case .shape(_, let kind, let start, let end, _, let width, _):
            let base = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            let pad = max(6, width)
            var padded = base.insetBy(dx: -pad, dy: -pad)
            if kind == .arrow,
               let head = StrokeGeometry.arrowHead(start: start, end: end, lineWidthPx: width, scaleFactor: scaleFactor)
            {
                for p in [head.left, head.right] {
                    padded = padded.union(CGRect(x: p.x, y: p.y, width: 0, height: 0).insetBy(dx: -4, dy: -4))
                }
            }
            return padded

        case .text(_, let origin, let text, _, let fontSizePx, let background):
            let size = TextLayoutHelper.measure(text: text, fontSizePx: fontSizePx)
            let pad: CGFloat = background != .none ? max(6, fontSizePx * 0.25) : 4
            return CGRect(
                x: origin.x - pad,
                y: origin.y - pad,
                width: max(20, size.width) + pad * 2,
                height: max(fontSizePx * 1.2, size.height) + pad * 2
            )

        case .counter(_, let center, _, _, let radiusPx), .magnifier(_, let center, let radiusPx, _):
            return CGRect(x: center.x - radiusPx, y: center.y - radiusPx, width: radiusPx * 2, height: radiusPx * 2)

        case .pixelate(_, let rect, _), .blur(_, let rect, _), .spotlight(_, let rect), .redact(_, let rect, _),
             .redactOutside(_, let rect, _), .image(_, let rect, _):
            return rect.standardized
        }
    }

    public func translated(by delta: CGPoint) -> Annotation {
        switch self {
        case .pen(let id, let pts, let color, let w):
            return .pen(id: id, points: pts.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }, color: color, lineWidthPx: w)
        case .highlighter(let id, let pts, let color, let w, let blend):
            return .highlighter(id: id, points: pts.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }, color: color, lineWidthPx: w, blendMode: blend)
        case .shape(let id, let kind, let s, let e, let color, let w, let fill):
            return .shape(
                id: id,
                kind: kind,
                start: CGPoint(x: s.x + delta.x, y: s.y + delta.y),
                end: CGPoint(x: e.x + delta.x, y: e.y + delta.y),
                color: color,
                lineWidthPx: w,
                fill: fill
            )
        case .text(let id, let origin, let text, let color, let fontSizePx, let background):
            return .text(
                id: id,
                origin: CGPoint(x: origin.x + delta.x, y: origin.y + delta.y),
                text: text,
                color: color,
                fontSizePx: fontSizePx,
                background: background
            )
        case .counter(let id, let center, let number, let color, let radiusPx):
            return .counter(
                id: id,
                center: CGPoint(x: center.x + delta.x, y: center.y + delta.y),
                number: number,
                color: color,
                radiusPx: radiusPx
            )
        case .pixelate(let id, let rect, let blockSizePx):
            return .pixelate(id: id, rect: rect.offsetBy(dx: delta.x, dy: delta.y), blockSizePx: blockSizePx)
        case .blur(let id, let rect, let radiusPx):
            return .blur(id: id, rect: rect.offsetBy(dx: delta.x, dy: delta.y), radiusPx: radiusPx)
        case .spotlight(let id, let rect):
            return .spotlight(id: id, rect: rect.offsetBy(dx: delta.x, dy: delta.y))
        case .magnifier(let id, let center, let radiusPx, let zoom):
            return .magnifier(
                id: id,
                center: CGPoint(x: center.x + delta.x, y: center.y + delta.y),
                radiusPx: radiusPx,
                zoom: zoom
            )
        case .redact(let id, let rect, let color):
            return .redact(id: id, rect: rect.offsetBy(dx: delta.x, dy: delta.y), color: color)
        case .redactOutside(let id, let rect, let color):
            return .redactOutside(id: id, rect: rect.offsetBy(dx: delta.x, dy: delta.y), color: color)
        case .image(let id, let rect, let image):
            return .image(id: id, rect: rect.offsetBy(dx: delta.x, dy: delta.y), image: image)
        }
    }

    public var handles: [(handle: ResizeHandle, point: CGPoint)] {
        switch self {
        case .shape(_, let kind, let start, let end, _, _, _):
            switch kind {
            case .arrow, .line:
                return [(.start, start), (.end, end)]
            case .rectangle, .ellipse:
                let r = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: abs(end.x - start.x),
                    height: abs(end.y - start.y)
                )
                return [
                    (.topLeft, CGPoint(x: r.minX, y: r.minY)),
                    (.topRight, CGPoint(x: r.maxX, y: r.minY)),
                    (.bottomLeft, CGPoint(x: r.minX, y: r.maxY)),
                    (.bottomRight, CGPoint(x: r.maxX, y: r.maxY)),
                ]
            }
        case .pixelate(_, let rect, _), .blur(_, let rect, _), .spotlight(_, let rect), .redact(_, let rect, _),
             .redactOutside(_, let rect, _), .image(_, let rect, _):
            let r = rect.standardized
            return [
                (.topLeft, CGPoint(x: r.minX, y: r.minY)),
                (.topRight, CGPoint(x: r.maxX, y: r.minY)),
                (.bottomLeft, CGPoint(x: r.minX, y: r.maxY)),
                (.bottomRight, CGPoint(x: r.maxX, y: r.maxY)),
            ]
        case .magnifier(_, let center, let radiusPx, _):
            return [(.bottomRight, CGPoint(x: center.x + radiusPx, y: center.y))]
        case .pen, .highlighter, .text, .counter:
            return []
        }
    }

    public func updatingHandle(_ handle: ResizeHandle, to point: CGPoint) -> Annotation {
        switch self {
        case .shape(let id, let kind, let start, let end, let color, let width, let fill):
            switch kind {
            case .arrow, .line:
                let newStart = handle == .start ? point : start
                let newEnd = handle == .end ? point : end
                return .shape(id: id, kind: kind, start: newStart, end: newEnd, color: color, lineWidthPx: width, fill: fill)
            case .rectangle, .ellipse:
                let r = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: abs(end.x - start.x),
                    height: abs(end.y - start.y)
                )
                let updated = Self.resizeRect(r, handle: handle, to: point)
                return .shape(
                    id: id,
                    kind: kind,
                    start: CGPoint(x: updated.minX, y: updated.minY),
                    end: CGPoint(x: updated.maxX, y: updated.maxY),
                    color: color,
                    lineWidthPx: width,
                    fill: fill
                )
            }
        case .pixelate(let id, let rect, let blockSizePx):
            return .pixelate(id: id, rect: Self.resizeRect(rect.standardized, handle: handle, to: point), blockSizePx: blockSizePx)
        case .blur(let id, let rect, let radiusPx):
            return .blur(id: id, rect: Self.resizeRect(rect.standardized, handle: handle, to: point), radiusPx: radiusPx)
        case .redactOutside(let id, let rect, let color):
            return .redactOutside(id: id, rect: Self.resizeRect(rect.standardized, handle: handle, to: point), color: color)
        case .image(let id, let rect, let image):
            return .image(id: id, rect: Self.resizeRectKeepingAspect(rect.standardized, handle: handle, to: point), image: image)
        case .spotlight(let id, let rect):
            return .spotlight(id: id, rect: Self.resizeRect(rect.standardized, handle: handle, to: point))
        case .magnifier(let id, let center, _, let zoom):
            let newRadius = max(24, hypot(point.x - center.x, point.y - center.y))
            return .magnifier(id: id, center: center, radiusPx: newRadius, zoom: zoom)
        case .redact(let id, let rect, let color):
            let updated = Self.resizeRect(rect.standardized, handle: handle, to: point)
            return .redact(id: id, rect: updated, color: color)
        case .pen, .highlighter, .text, .counter:
            return self
        }
    }

    private static func resizeRect(_ r: CGRect, handle: ResizeHandle, to pt: CGPoint) -> CGRect {
        var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
        switch handle {
        case .topLeft: minX = pt.x; minY = pt.y
        case .topRight: maxX = pt.x; minY = pt.y
        case .bottomLeft: minX = pt.x; maxY = pt.y
        case .bottomRight: maxX = pt.x; maxY = pt.y
        case .start, .end: break
        }
        return CGRect(x: min(minX, maxX), y: min(minY, maxY), width: abs(maxX - minX), height: abs(maxY - minY))
    }

    /// Scales `r` from the corner opposite `handle` so pictures never distort.
    private static func resizeRectKeepingAspect(_ r: CGRect, handle: ResizeHandle, to pt: CGPoint) -> CGRect {
        guard r.width > 0, r.height > 0 else { return r }
        let growsLeft = handle == .topLeft || handle == .bottomLeft
        let growsUp = handle == .topLeft || handle == .topRight
        let anchor = CGPoint(x: growsLeft ? r.maxX : r.minX, y: growsUp ? r.maxY : r.minY)
        let reachX = growsLeft ? anchor.x - pt.x : pt.x - anchor.x
        let reachY = growsUp ? anchor.y - pt.y : pt.y - anchor.y
        let scale = max(reachX / r.width, reachY / r.height, 16 / min(r.width, r.height))
        let w = r.width * scale
        let h = r.height * scale
        return CGRect(x: growsLeft ? anchor.x - w : anchor.x, y: growsUp ? anchor.y - h : anchor.y, width: w, height: h)
    }

    public func hitTest(point: CGPoint, tolerancePx: CGFloat, scaleFactor: CGFloat = 1) -> Bool {
        intersectsSegment(from: point, to: point, radiusPx: tolerancePx, scaleFactor: scaleFactor)
    }

    /// Swept-segment hit test so fast eraser drags never skip over thin strokes.
    public func intersectsSegment(from a: CGPoint, to b: CGPoint, radiusPx: CGFloat, scaleFactor: CGFloat = 1) -> Bool {
        let segBounds = CGRect(
            x: min(a.x, b.x) - radiusPx,
            y: min(a.y, b.y) - radiusPx,
            width: abs(b.x - a.x) + radiusPx * 2,
            height: abs(b.y - a.y) + radiusPx * 2
        )
        let box = bounds(scaleFactor: scaleFactor)
        guard box.insetBy(dx: -radiusPx, dy: -radiusPx).intersects(segBounds) else { return false }

        switch self {
        case .pen(_, let pts, _, let w), .highlighter(_, let pts, _, let w, _):
            let threshold = radiusPx + w * 0.5
            guard !pts.isEmpty else { return false }
            if pts.count == 1 {
                return StrokeGeometry.distancePointToSegment(pts[0], a, b) <= threshold
            }
            for i in 0..<(pts.count - 1) {
                if StrokeGeometry.distanceSegmentToSegment(a, b, pts[i], pts[i + 1]) <= threshold {
                    return true
                }
            }
            return false

        case .shape(_, let kind, let start, let end, _, let w, let fill):
            let filled = fill != nil
            let threshold = radiusPx + w * 0.5
            switch kind {
            case .arrow, .line:
                if StrokeGeometry.distanceSegmentToSegment(a, b, start, end) <= threshold { return true }
                // The arrowhead wings reach well beyond the shaft on short or thin arrows.
                guard kind == .arrow,
                      let head = StrokeGeometry.arrowHead(start: start, end: end, lineWidthPx: w, scaleFactor: scaleFactor)
                else { return false }
                return StrokeGeometry.distanceSegmentToSegment(a, b, head.tip, head.left) <= radiusPx
                    || StrokeGeometry.distanceSegmentToSegment(a, b, head.tip, head.right) <= radiusPx
                    || StrokeGeometry.distanceSegmentToSegment(a, b, head.left, head.right) <= radiusPx
            case .rectangle:
                let r = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: abs(end.x - start.x),
                    height: abs(end.y - start.y)
                )
                if filled {
                    return r.insetBy(dx: -threshold, dy: -threshold).intersects(segBounds)
                }
                let tl = CGPoint(x: r.minX, y: r.minY)
                let tr = CGPoint(x: r.maxX, y: r.minY)
                let bl = CGPoint(x: r.minX, y: r.maxY)
                let br = CGPoint(x: r.maxX, y: r.maxY)
                return StrokeGeometry.distanceSegmentToSegment(a, b, tl, tr) <= threshold
                    || StrokeGeometry.distanceSegmentToSegment(a, b, tr, br) <= threshold
                    || StrokeGeometry.distanceSegmentToSegment(a, b, br, bl) <= threshold
                    || StrokeGeometry.distanceSegmentToSegment(a, b, bl, tl) <= threshold
            case .ellipse:
                let r = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: abs(end.x - start.x),
                    height: abs(end.y - start.y)
                )
                guard r.width > 1, r.height > 1 else { return false }
                let cx = r.midX, cy = r.midY
                let rx = r.width * 0.5, ry = r.height * 0.5
                // Sample points along segment a..b to check distance to ellipse boundary / interior.
                let steps = max(1, Int(ceil(hypot(b.x - a.x, b.y - a.y) / 6.0)))
                for s in 0...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let px = a.x + (b.x - a.x) * t
                    let py = a.y + (b.y - a.y) * t
                    let nx = (px - cx) / rx
                    let ny = (py - cy) / ry
                    let normDist = hypot(nx, ny)
                    if filled {
                        if normDist <= 1.0 + threshold / max(1, min(rx, ry)) { return true }
                    } else {
                        let radialScale = min(rx, ry)
                        if abs(normDist - 1.0) * radialScale <= threshold { return true }
                    }
                }
                return false
            }

        case .counter(_, let center, _, _, let circleRadius), .magnifier(_, let center, let circleRadius, _):
            return StrokeGeometry.distancePointToSegment(center, a, b) <= circleRadius + radiusPx

        case .redactOutside(_, let rect, _):
            // Only the edge of the kept area is grabbable, so content inside it stays clickable.
            let r = rect.standardized
            return !r.insetBy(dx: radiusPx, dy: radiusPx).contains(a) || !r.insetBy(dx: radiusPx, dy: radiusPx).contains(b)

        case .text, .pixelate, .blur, .spotlight, .redact, .image:
            return box.insetBy(dx: -radiusPx, dy: -radiusPx).intersects(segBounds)
        }
    }
}

public enum TextLayoutHelper {
    /// Resolves true San Francisco Semibold (`.SFNS-Semibold`) via CoreText's system UI font API
    /// instead of a PostScript name lookup (which silently falls back to Helvetica on macOS).
    public static func makeFont(sizePx: CGFloat) -> CTFont {
        let size = max(8, sizePx)
        guard let base = CTFontCreateUIFontForLanguage(.system, size, nil) else {
            return CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        }
        let traits: [CFString: Any] = [
            kCTFontWeightTrait: 0.30, // Semibold
        ]
        let desc = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base),
            [kCTFontTraitsAttribute: traits as CFDictionary] as CFDictionary
        )
        return CTFontCreateCopyWithAttributes(base, size, nil, desc)
    }

    /// Resolves true San Francisco Rounded Bold (`.AppleSystemUIFontRounded-Bold`) for step counters.
    public static func makeRoundedBoldFont(sizePx: CGFloat) -> CTFont {
        let size = max(8, sizePx)
        guard let base = CTFontCreateUIFontForLanguage(.system, size, nil) else {
            return CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        }
        let traits: [CFString: Any] = [
            kCTFontWeightTrait: 0.40, // Bold
            "NSCTFontUIFontDesignTrait" as CFString: "NSCTFontUIFontDesignRounded" as CFString,
        ]
        let desc = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(base),
            [kCTFontTraitsAttribute: traits as CFDictionary] as CFDictionary
        )
        return CTFontCreateCopyWithAttributes(base, size, nil, desc)
    }

    public static func measure(text: String, fontSizePx: CGFloat) -> CGSize {
        let lines = text.isEmpty ? [" "] : text.components(separatedBy: "\n")
        let font = makeFont(sizePx: fontSizePx)
        let lineHeight = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
        var maxWidth: CGFloat = 0
        for line in lines {
            let attr = NSAttributedString(
                string: line.isEmpty ? " " : line,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            let ctLine = CTLineCreateWithAttributedString(attr)
            let w = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            if w > maxWidth { maxWidth = w }
        }
        return CGSize(width: ceil(maxWidth), height: max(lineHeight, lineHeight * CGFloat(lines.count)))
    }
}

public enum StrokeGeometry {
    /// Unified arrowhead sizing shared by `DocumentRenderer` and `EditorCanvasView`'s live preview
    /// so Retina arrowheads match 1:1 between drag preview and committed render.
    public static func arrowHeadLength(lineWidthPx: CGFloat, lengthPx: CGFloat, scaleFactor: CGFloat) -> CGFloat {
        let cap = max(24, 28 * max(1, scaleFactor))
        let desired = max(lineWidthPx * 3.6, min(cap, lengthPx * 0.35))
        return min(desired, lengthPx * 0.72)
    }

    public struct ArrowHead: Equatable, Sendable {
        public let tip: CGPoint
        public let left: CGPoint
        public let right: CGPoint
        public let shaftEnd: CGPoint
    }

    /// Arrowhead triangle shared by the renderer, the live preview and hit-testing.
    public static func arrowHead(start: CGPoint, end: CGPoint, lineWidthPx: CGFloat, scaleFactor: CGFloat) -> ArrowHead? {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0.5 else { return nil }
        let angle = atan2(dy, dx)
        let head = arrowHeadLength(lineWidthPx: lineWidthPx, lengthPx: length, scaleFactor: scaleFactor)
        let spread: CGFloat = .pi / 6.5
        return ArrowHead(
            tip: end,
            left: CGPoint(x: end.x - head * cos(angle - spread), y: end.y - head * sin(angle - spread)),
            right: CGPoint(x: end.x - head * cos(angle + spread), y: end.y - head * sin(angle + spread)),
            shaftEnd: CGPoint(x: end.x - cos(angle) * (head * 0.65), y: end.y - sin(angle) * (head * 0.65))
        )
    }

    /// Ramer–Douglas–Peucker polyline simplification (epsilon ~0.5–1.0 px on commit).
    public static func simplifyRDP(_ points: [CGPoint], epsilon: CGFloat) -> [CGPoint] {
        guard points.count > 2, epsilon > 0 else { return points }
        var maxDist: CGFloat = 0
        var maxIndex = 0
        let first = points[0]
        let last = points[points.count - 1]

        for i in 1..<(points.count - 1) {
            let d = distancePointToSegment(points[i], first, last)
            if d > maxDist {
                maxDist = d
                maxIndex = i
            }
        }

        if maxDist > epsilon {
            let left = simplifyRDP(Array(points[0...maxIndex]), epsilon: epsilon)
            let right = simplifyRDP(Array(points[maxIndex..<points.count]), epsilon: epsilon)
            return Array(left.dropLast()) + right
        } else {
            return [first, last]
        }
    }

    /// Builds a smooth midpoint-quadratic CGPath from sampled points.
    public static func smoothedMidpointPath(for points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 1 {
            path.addLine(to: CGPoint(x: first.x + 0.1, y: first.y + 0.1))
            return path
        }
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(
                x: (points[i].x + points[i + 1].x) * 0.5,
                y: (points[i].y + points[i + 1].y) * 0.5
            )
            path.addQuadCurve(to: mid, control: points[i])
        }
        path.addLine(to: points[points.count - 1])
        return path
    }

    /// Samples a small patch of `image` around `pixelPoint` (top-left origin) and selects
    /// `.multiplyOnLight` vs `.screenOnDark` based on median perceptual luminance.
    public static func recommendHighlighterBlendMode(
        in image: CGImage,
        around pixelPoint: CGPoint,
        patchRadius: Int = 10
    ) -> HighlighterBlendMode {
        let cx = max(0, min(image.width - 1, Int(pixelPoint.x.rounded())))
        let cy = max(0, min(image.height - 1, Int(pixelPoint.y.rounded())))
        let x0 = max(0, cx - patchRadius)
        let y0 = max(0, cy - patchRadius)
        let x1 = min(image.width, cx + patchRadius + 1)
        let y1 = min(image.height, cy + patchRadius + 1)
        let w = x1 - x0
        let h = y1 - y0
        guard w > 0, h > 0,
              let patch = image.cropping(to: CGRect(x: x0, y: y0, width: w, height: h)),
              let bytes = ImageEncoder.rgba8Bytes(for: patch)
        else {
            return .multiplyOnLight
        }

        let count = w * h
        var lumas: [Double] = []
        lumas.reserveCapacity(count)
        for i in 0..<count {
            let idx = i * 4
            let r = Double(bytes[idx]) / 255.0
            let g = Double(bytes[idx + 1]) / 255.0
            let b = Double(bytes[idx + 2]) / 255.0
            lumas.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
        }
        lumas.sort()
        let median = lumas[lumas.count / 2]
        return median < 0.45 ? .screenOnDark : .multiplyOnLight
    }

    public static func distancePointToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let abx = b.x - a.x
        let aby = b.y - a.y
        let lenSq = abx * abx + aby * aby
        if lenSq < 1e-6 {
            return hypot(p.x - a.x, p.y - a.y)
        }
        let t = max(0, min(1, ((p.x - a.x) * abx + (p.y - a.y) * aby) / lenSq))
        let projX = a.x + t * abx
        let projY = a.y + t * aby
        return hypot(p.x - projX, p.y - projY)
    }

    public static func distanceSegmentToSegment(_ p1: CGPoint, _ p2: CGPoint, _ q1: CGPoint, _ q2: CGPoint) -> CGFloat {
        if segmentsIntersect(p1, p2, q1, q2) { return 0 }
        return min(
            min(distancePointToSegment(p1, q1, q2), distancePointToSegment(p2, q1, q2)),
            min(distancePointToSegment(q1, p1, p2), distancePointToSegment(q2, p1, p2))
        )
    }

    private static func segmentsIntersect(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func cross(_ o: CGPoint, _ u: CGPoint, _ v: CGPoint) -> CGFloat {
            (u.x - o.x) * (v.y - o.y) - (u.y - o.y) * (v.x - o.x)
        }
        let d1 = cross(c, d, a)
        let d2 = cross(c, d, b)
        let d3 = cross(a, b, c)
        let d4 = cross(a, b, d)
        if ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0)) {
            return true
        }
        return false
    }
}
