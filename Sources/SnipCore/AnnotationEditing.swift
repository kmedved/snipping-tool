import CoreGraphics
import Foundation

public extension Annotation {
    /// The same annotation under a new identity.
    func withID(_ id: UUID) -> Annotation {
        switch self {
        case .pen(_, let p, let c, let w): return .pen(id: id, points: p, color: c, lineWidthPx: w)
        case .highlighter(_, let p, let c, let w, let b): return .highlighter(id: id, points: p, color: c, lineWidthPx: w, blendMode: b)
        case .shape(_, let k, let s, let e, let c, let w, let f): return .shape(id: id, kind: k, start: s, end: e, color: c, lineWidthPx: w, fill: f)
        case .text(_, let o, let t, let c, let f, let b): return .text(id: id, origin: o, text: t, color: c, fontSizePx: f, background: b)
        case .counter(_, let p, let n, let c, let r): return .counter(id: id, center: p, number: n, color: c, radiusPx: r)
        case .pixelate(_, let r, let b): return .pixelate(id: id, rect: r, blockSizePx: b)
        case .blur(_, let r, let b): return .blur(id: id, rect: r, radiusPx: b)
        case .spotlight(_, let r): return .spotlight(id: id, rect: r)
        case .magnifier(_, let p, let r, let z): return .magnifier(id: id, center: p, radiusPx: r, zoom: z)
        case .redact(_, let r, let c): return .redact(id: id, rect: r, color: c)
        case .redactOutside(_, let r, let c): return .redactOutside(id: id, rect: r, color: c)
        case .image(_, let r, let i): return .image(id: id, rect: r, image: i)
        }
    }

    /// Main color, for annotations that have an adjustable one.
    var color: SRGBColor? {
        switch self {
        case .pen(_, _, let c, _), .highlighter(_, _, let c, _, _), .shape(_, _, _, _, let c, _, _),
             .text(_, _, _, let c, _, _), .counter(_, _, _, let c, _):
            return c
        default:
            return nil
        }
    }

    func recolored(_ color: SRGBColor) -> Annotation {
        switch self {
        case .pen(let id, let p, _, let w): return .pen(id: id, points: p, color: color, lineWidthPx: w)
        case .highlighter(let id, let p, _, let w, let b): return .highlighter(id: id, points: p, color: color, lineWidthPx: w, blendMode: b)
        case .shape(let id, let k, let s, let e, _, let w, let f): return .shape(id: id, kind: k, start: s, end: e, color: color, lineWidthPx: w, fill: f)
        case .text(let id, let o, let t, _, let f, let b): return .text(id: id, origin: o, text: t, color: color, fontSizePx: f, background: b)
        case .counter(let id, let p, let n, _, let r): return .counter(id: id, center: p, number: n, color: color, radiusPx: r)
        default: return self
        }
    }

    /// Stroke width, font size, counter radius, pixel block or blur strength in pixels, whichever applies.
    var sizePx: CGFloat? {
        switch self {
        case .pen(_, _, _, let w), .highlighter(_, _, _, let w, _), .shape(_, _, _, _, _, let w, _): return w
        case .text(_, _, _, _, let f, _): return f
        case .counter(_, _, _, _, let r): return r
        case .pixelate(_, _, let b), .blur(_, _, let b): return b
        default: return nil
        }
    }

    func resized(toSizePx size: CGFloat) -> Annotation {
        switch self {
        case .pen(let id, let p, let c, _): return .pen(id: id, points: p, color: c, lineWidthPx: size)
        case .highlighter(let id, let p, let c, _, let b): return .highlighter(id: id, points: p, color: c, lineWidthPx: size, blendMode: b)
        case .shape(let id, let k, let s, let e, let c, _, let f): return .shape(id: id, kind: k, start: s, end: e, color: c, lineWidthPx: size, fill: f)
        case .text(let id, let o, let t, let c, _, let b): return .text(id: id, origin: o, text: t, color: c, fontSizePx: size, background: b)
        case .counter(let id, let p, let n, let c, _): return .counter(id: id, center: p, number: n, color: c, radiusPx: size)
        case .pixelate(let id, let r, _): return .pixelate(id: id, rect: r, blockSizePx: size)
        case .blur(let id, let r, _): return .blur(id: id, rect: r, radiusPx: size)
        default: return self
        }
    }

    func filled(_ fill: SRGBColor?) -> Annotation {
        guard case .shape(let id, let k, let s, let e, let c, let w, _) = self, k == .rectangle || k == .ellipse else { return self }
        return .shape(id: id, kind: k, start: s, end: e, color: c, lineWidthPx: w, fill: fill)
    }

    func withTextBackground(_ background: TextBackground) -> Annotation {
        guard case .text(let id, let o, let t, let c, let f, _) = self else { return self }
        return .text(id: id, origin: o, text: t, color: c, fontSizePx: f, background: background)
    }
}
