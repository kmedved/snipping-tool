import CoreGraphics
import CoreText
import Foundation

/// Single pure CoreGraphics renderer shared by the Editor canvas composite layer,
/// clipboard export, Save As, Auto-Save, Drag-Out, Share, and OCR.
/// Guarantees on-screen preview and exported bytes are bit-for-bit identical.
public enum DocumentRenderer {
    public static func render(_ document: SnipDocument) -> CGImage? {
        let base = document.baseImage
        let fullBounds = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let cropRect: CGRect
        if let crop = document.cropRect?.rect.integral {
            let clamped = crop.intersection(fullBounds)
            guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
            cropRect = clamped
        } else {
            cropRect = fullBounds
        }

        let outW = Int(cropRect.width)
        let outH = Int(cropRect.height)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .none

        // 1. Draw the base image upright aligned to the crop origin.
        // In default CGContext (bottom-left origin), top-left cropRect maps to:
        // drawOriginX = -cropRect.minX
        // drawOriginY = -(base.height - cropRect.maxY)
        let baseDrawRect = CGRect(
            x: -cropRect.minX,
            y: -(CGFloat(base.height) - cropRect.maxY),
            width: CGFloat(base.width),
            height: CGFloat(base.height)
        )
        ctx.draw(base, in: baseDrawRect)

        // Flip context to top-left SnipPixel coordinate space, translated by -cropRect.origin.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(outH))
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -cropRect.minX, y: -cropRect.minY)

        // 2. Draw Highlighter transparency layers right above the base image (below all other annotations).
        // Drawing all same-blend highlighter strokes into one transparency layer guarantees overlapping
        // strokes NEVER double-darken or double-brighten.
        let lightHighlighters = document.annotations.compactMap { ann -> ([CGPoint], SRGBColor, CGFloat)? in
            if case .highlighter(_, let pts, let color, let w, .multiplyOnLight) = ann {
                return (pts, color, w)
            }
            return nil
        }
        if !lightHighlighters.isEmpty {
            ctx.saveGState()
            ctx.setBlendMode(.multiply)
            ctx.setAlpha(1.0)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            for (pts, color, width) in lightHighlighters {
                drawStroke(pts, color: SRGBColor(r: color.r, g: color.g, b: color.b, a: 1.0), lineWidth: width, cap: .round, in: ctx)
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        let darkHighlighters = document.annotations.compactMap { ann -> ([CGPoint], SRGBColor, CGFloat)? in
            if case .highlighter(_, let pts, let color, let w, .screenOnDark) = ann {
                return (pts, color, w)
            }
            return nil
        }
        if !darkHighlighters.isEmpty {
            ctx.saveGState()
            ctx.setBlendMode(.screen)
            ctx.setAlpha(1.0)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            for (pts, color, width) in darkHighlighters {
                // Pre-scale RGB by 0.38 for crisp dark-mode contrast (~5.4:1 with untinted white text).
                let scaled = color.scaledRGB(by: 0.38)
                drawStroke(pts, color: SRGBColor(r: scaled.r, g: scaled.g, b: scaled.b, a: 1.0), lineWidth: width, cap: .round, in: ctx)
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        // 3. Draw Pen, Shapes, and Text in creation order.
        for ann in document.annotations {
            switch ann {
            case .pen(_, let pts, let color, let width):
                drawStroke(pts, color: color, lineWidth: width, cap: .round, in: ctx)
            case .shape(_, let kind, let start, let end, let color, let width, let filled):
                drawShape(kind: kind, start: start, end: end, color: color, lineWidth: width, filled: filled, in: ctx)
            case .text(_, let origin, let text, let color, let fontSizePx, let hasBackdrop):
                drawText(text, at: origin, color: color, fontSizePx: fontSizePx, hasBackdrop: hasBackdrop, in: ctx)
            case .highlighter, .redact:
                break
            }
        }

        // 4. Draw Solid Opaque Redactions LAST so redacted regions ALWAYS completely obscure
        // everything beneath them (including earlier annotations) before OCR or export.
        for ann in document.annotations {
            if case .redact(_, let rect, let color) = ann {
                ctx.saveGState()
                ctx.setBlendMode(.normal)
                ctx.setAlpha(1.0)
                ctx.setFillColor(SRGBColor(r: color.r, g: color.g, b: color.b, a: 1.0).cgColor)
                ctx.fill(rect.standardized)
                ctx.restoreGState()
            }
        }

        ctx.restoreGState()
        return ctx.makeImage()
    }

    private static func drawStroke(
        _ points: [CGPoint],
        color: SRGBColor,
        lineWidth: CGFloat,
        cap: CGLineCap,
        in ctx: CGContext
    ) {
        guard !points.isEmpty else { return }
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(cap)
        ctx.setLineJoin(.round)
        ctx.addPath(StrokeGeometry.smoothedMidpointPath(for: points))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawShape(
        kind: ShapeKind,
        start: CGPoint,
        end: CGPoint,
        color: SRGBColor,
        lineWidth: CGFloat,
        filled: Bool,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch kind {
        case .line:
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

        case .arrow:
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 0.5 else {
                ctx.restoreGState()
                return
            }
            let angle = atan2(dy, dx)
            let headLength = max(lineWidth * 3.8, min(42, length * 0.35))
            let headAngle: CGFloat = .pi / 6.5

            // Shorten shaft slightly so rounded line cap doesn't poke past the crisp arrow tip.
            let shaftEnd = CGPoint(
                x: end.x - cos(angle) * (headLength * 0.65),
                y: end.y - sin(angle) * (headLength * 0.65)
            )
            ctx.move(to: start)
            ctx.addLine(to: shaftEnd)
            ctx.strokePath()

            let p1 = CGPoint(
                x: end.x - headLength * cos(angle - headAngle),
                y: end.y - headLength * sin(angle - headAngle)
            )
            let p2 = CGPoint(
                x: end.x - headLength * cos(angle + headAngle),
                y: end.y - headLength * sin(angle + headAngle)
            )
            ctx.beginPath()
            ctx.move(to: end)
            ctx.addLine(to: p1)
            ctx.addLine(to: p2)
            ctx.closePath()
            ctx.fillPath()

        case .rectangle:
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            if filled {
                ctx.fill(rect)
            } else {
                ctx.stroke(rect)
            }

        case .ellipse:
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            if filled {
                ctx.fillEllipse(in: rect)
            } else {
                ctx.strokeEllipse(in: rect)
            }
        }
        ctx.restoreGState()
    }

    /// Renders multi-line Core Text upright inside our y-down flipped `CGContext`.
    private static func drawText(
        _ text: String,
        at origin: CGPoint,
        color: SRGBColor,
        fontSizePx: CGFloat,
        hasBackdrop: Bool,
        in ctx: CGContext
    ) {
        guard !text.isEmpty else { return }
        let font = TextLayoutHelper.makeFont(sizePx: fontSizePx)
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        let lineHeight = ceil(ascent + descent + leading)
        let lines = text.components(separatedBy: "\n")

        if hasBackdrop {
            let measured = TextLayoutHelper.measure(text: text, fontSizePx: fontSizePx)
            let pad = max(6, fontSizePx * 0.25)
            let bgRect = CGRect(
                x: origin.x - pad,
                y: origin.y - pad,
                width: measured.width + pad * 2,
                height: measured.height + pad * 2
            )
            let luma = 0.2126 * color.r + 0.7152 * color.g + 0.0722 * color.b
            let bgColor = luma > 0.55
                ? SRGBColor(r: 0.08, g: 0.08, b: 0.10, a: 0.82)
                : SRGBColor(r: 1.0, g: 1.0, b: 1.0, a: 0.88)
            ctx.saveGState()
            ctx.setFillColor(bgColor.cgColor)
            let path = CGPath(roundedRect: bgRect, cornerWidth: pad * 0.85, cornerHeight: pad * 0.85, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.restoreGState()
        }

        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
        ]

        for (index, lineText) in lines.enumerated() {
            let baselineY = origin.y + ascent + CGFloat(index) * lineHeight
            let attrStr = NSAttributedString(string: lineText, attributes: attrs)
            let ctLine = CTLineCreateWithAttributedString(attrStr)

            // Flip locally around the line baseline & reset textMatrix so glyphs are upright, never mirrored.
            ctx.saveGState()
            ctx.translateBy(x: origin.x, y: baselineY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textMatrix = .identity
            ctx.textPosition = .zero
            CTLineDraw(ctLine, ctx)
            ctx.restoreGState()
        }
    }
}
