import CoreGraphics
import CoreText
import Foundation

/// Single pure CoreGraphics renderer shared by the Editor canvas composite layer,
/// clipboard export, Save As, Auto-Save, Drag-Out, Share, Pin, and OCR.
/// Guarantees on-screen preview and exported bytes are bit-for-bit identical.
public enum DocumentRenderer {
    public static func backdropPaddingPx(forContentSize size: CGSize, scaleFactor: CGFloat) -> CGFloat {
        let minDim = min(size.width, size.height)
        return max(28 * scaleFactor, min(96 * scaleFactor, (minDim * 0.08).rounded()))
    }

    /// Renders the content image (annotations + redactions + crop) without backdrop framing.
    public static func renderContent(_ document: SnipDocument) -> CGImage? {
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

        // 1. Draw base image upright aligned to crop origin.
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

        // 2. Pixelate regions on base image (drawn before redactions; redactions drawn last override everything).
        for ann in document.annotations {
            if case .pixelate(_, let rect, let blockSizePx) = ann {
                drawPixelated(rect: rect.standardized, blockSizePx: blockSizePx, from: base, in: ctx)
            }
        }

        // 3. Highlighter transparency layers right above base/pixelate.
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
                let scaled = color.scaledRGB(by: 0.38)
                drawStroke(pts, color: SRGBColor(r: scaled.r, g: scaled.g, b: scaled.b, a: 1.0), lineWidth: width, cap: .round, in: ctx)
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        // 4. Spotlight dimming layer (dims everything outside the union of spotlight rects).
        let spotlights = document.annotations.compactMap { ann -> CGRect? in
            if case .spotlight(_, let rect) = ann { return rect.standardized }
            return nil
        }
        if !spotlights.isEmpty {
            ctx.saveGState()
            let dimPath = CGMutablePath()
            dimPath.addRect(fullBounds)
            for r in spotlights {
                dimPath.addRect(r)
            }
            ctx.setFillColor(SRGBColor(r: 0, g: 0, b: 0, a: 0.48).cgColor)
            ctx.addPath(dimPath)
            ctx.fillPath(using: .evenOdd)

            // Crisp bright hairline around each spotlighted region
            ctx.setStrokeColor(SRGBColor(r: 1, g: 1, b: 1, a: 0.42).cgColor)
            ctx.setLineWidth(max(1, document.scaleFactor))
            for r in spotlights {
                ctx.stroke(r)
            }
            ctx.restoreGState()
        }

        // 5. Pen, Shapes, Text, and Step Counters in creation order.
        for ann in document.annotations {
            switch ann {
            case .pen(_, let pts, let color, let width):
                drawStroke(pts, color: color, lineWidth: width, cap: .round, in: ctx)
            case .shape(_, let kind, let start, let end, let color, let width, let filled):
                drawShape(kind: kind, start: start, end: end, color: color, lineWidth: width, filled: filled, in: ctx)
            case .text(_, let origin, let text, let color, let fontSizePx, let hasBackdrop):
                drawText(text, at: origin, color: color, fontSizePx: fontSizePx, hasBackdrop: hasBackdrop, in: ctx)
            case .counter(_, let center, let number, let color, let radiusPx):
                drawCounter(number: number, center: center, color: color, radiusPx: radiusPx, scaleFactor: document.scaleFactor, in: ctx)
            case .highlighter, .pixelate, .spotlight, .magnifier, .redact:
                break
            }
        }

        // 6. Solid Opaque Redactions drawn BEFORE Magnifiers so magnifier sampling NEVER leaks redacted pixels.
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

        // 7. Magnifier bubbles sample the post-redaction snapshot so secrets can never leak through a loupe!
        let magnifiers = document.annotations.compactMap { ann -> (CGPoint, CGFloat, CGFloat)? in
            if case .magnifier(_, let center, let radiusPx, let zoom) = ann {
                return (center, radiusPx, zoom)
            }
            return nil
        }
        if !magnifiers.isEmpty, let postRedactSnapshot = ctx.makeImage() {
            for (center, radiusPx, zoom) in magnifiers {
                drawMagnifier(
                    center: center,
                    radiusPx: radiusPx,
                    zoom: zoom,
                    cropOrigin: cropRect.origin,
                    postRedactImage: postRedactSnapshot,
                    scaleFactor: document.scaleFactor,
                    in: ctx
                )
            }
        }

        // Re-assert solid redactions on top if any magnifier overlapped a redaction edge.
        if !magnifiers.isEmpty {
            for ann in document.annotations {
                if case .redact(_, let rect, let color) = ann {
                    ctx.saveGState()
                    ctx.setFillColor(SRGBColor(r: color.r, g: color.g, b: color.b, a: 1.0).cgColor)
                    ctx.fill(rect.standardized)
                    ctx.restoreGState()
                }
            }
        }

        ctx.restoreGState()
        return ctx.makeImage()
    }

    public static func render(_ document: SnipDocument) -> CGImage? {
        guard let content = renderContent(document) else { return nil }
        guard document.backdrop != .none else { return content }
        return applyBackdrop(document.backdrop, to: content, scaleFactor: document.scaleFactor)
    }

    private static func applyBackdrop(_ preset: BackdropPreset, to content: CGImage, scaleFactor: CGFloat) -> CGImage? {
        let contentSize = CGSize(width: content.width, height: content.height)
        let pad = backdropPaddingPx(forContentSize: contentSize, scaleFactor: scaleFactor)
        let outW = Int((contentSize.width + pad * 2).rounded())
        let outH = Int((contentSize.height + pad * 2).rounded())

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
            return content
        }

        let (c1, c2) = preset.gradientColors
        let colors = [c1.cgColor, c2.cgColor] as CFArray
        if let grad = CGGradient(colorsSpace: ImageEncoder.sRGBColorSpace, colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: 0, y: CGFloat(outH)),
                end: CGPoint(x: CGFloat(outW), y: 0),
                options: []
            )
        }

        let cardRect = CGRect(x: pad, y: pad, width: contentSize.width, height: contentSize.height)
        let cornerRadius = min(14 * scaleFactor, min(contentSize.width, contentSize.height) * 0.12)
        let roundedPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        // Drop shadow behind rounded screenshot card
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -10 * scaleFactor),
            blur: 28 * scaleFactor,
            color: SRGBColor(r: 0, g: 0, b: 0, a: 0.38).cgColor
        )
        ctx.setFillColor(SRGBColor.black.cgColor)
        ctx.addPath(roundedPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Draw screenshot clipped to rounded corners
        ctx.saveGState()
        ctx.addPath(roundedPath)
        ctx.clip()
        ctx.interpolationQuality = .high
        ctx.draw(content, in: cardRect)
        ctx.restoreGState()

        // Subtle crisp 1px rim highlight
        ctx.saveGState()
        ctx.setStrokeColor(SRGBColor(r: 1, g: 1, b: 1, a: 0.22).cgColor)
        ctx.setLineWidth(max(1, scaleFactor))
        ctx.addPath(roundedPath)
        ctx.strokePath()
        ctx.restoreGState()

        return ctx.makeImage()
    }

    private static func drawPixelated(rect: CGRect, blockSizePx: CGFloat, from base: CGImage, in ctx: CGContext) {
        let full = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let clamped = rect.integral.intersection(full)
        guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else { return }
        guard let sub = base.cropping(to: clamped),
              let bytes = ImageEncoder.rgba8Bytes(for: sub)
        else { return }

        let w = Int(clamped.width)
        let h = Int(clamped.height)
        let block = max(4, Int(blockSizePx.rounded()))

        ctx.saveGState()
        var y = 0
        while y < h {
            let bh = min(block, h - y)
            var x = 0
            while x < w {
                let bw = min(block, w - x)
                var sumR = 0, sumG = 0, sumB = 0, sumA = 0
                let count = bw * bh
                for by in y..<(y + bh) {
                    let rowBase = by * w * 4
                    for bx in x..<(x + bw) {
                        let idx = rowBase + bx * 4
                        sumR += Int(bytes[idx])
                        sumG += Int(bytes[idx + 1])
                        sumB += Int(bytes[idx + 2])
                        sumA += Int(bytes[idx + 3])
                    }
                }
                let avg = SRGBColor(
                    r: Double(sumR) / Double(count * 255),
                    g: Double(sumG) / Double(count * 255),
                    b: Double(sumB) / Double(count * 255),
                    a: Double(sumA) / Double(count * 255)
                )
                ctx.setFillColor(avg.cgColor)
                ctx.fill(CGRect(x: clamped.minX + CGFloat(x), y: clamped.minY + CGFloat(y), width: CGFloat(bw), height: CGFloat(bh)))
                x += block
            }
            y += block
        }
        ctx.restoreGState()
    }

    private static func drawCounter(
        number: Int,
        center: CGPoint,
        color: SRGBColor,
        radiusPx: CGFloat,
        scaleFactor: CGFloat,
        in ctx: CGContext
    ) {
        let circleRect = CGRect(x: center.x - radiusPx, y: center.y - radiusPx, width: radiusPx * 2, height: radiusPx * 2)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 2 * scaleFactor),
            blur: 5 * scaleFactor,
            color: SRGBColor(r: 0, g: 0, b: 0, a: 0.35).cgColor
        )
        ctx.setFillColor(color.cgColor)
        ctx.fillEllipse(in: circleRect)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(SRGBColor.white.cgColor)
        ctx.setLineWidth(max(1.5, 2.0 * scaleFactor))
        ctx.strokeEllipse(in: circleRect)
        ctx.restoreGState()

        let text = "\(number)"
        let fontSize = radiusPx * (number >= 10 ? 1.0 : 1.18)
        let font = CTFontCreateWithName("SFProRounded-Bold" as CFString, fontSize, nil)
        let luma = 0.2126 * color.r + 0.7152 * color.g + 0.0722 * color.b
        let textColor = luma > 0.68 ? SRGBColor.black : SRGBColor.white
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor.cgColor,
        ]
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let bounds = CTLineGetBoundsWithOptions(ctLine, .useGlyphPathBounds)

        ctx.saveGState()
        ctx.translateBy(x: center.x - bounds.midX, y: center.y + bounds.midY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
    }

    private static func drawMagnifier(
        center: CGPoint,
        radiusPx: CGFloat,
        zoom: CGFloat,
        cropOrigin: CGPoint,
        postRedactImage: CGImage,
        scaleFactor: CGFloat,
        in ctx: CGContext
    ) {
        let localCenterX = center.x - cropOrigin.x
        let localCenterY = center.y - cropOrigin.y
        let sampleRadius = max(6, radiusPx / max(1.2, zoom))
        let srcRect = CGRect(
            x: localCenterX - sampleRadius,
            y: localCenterY - sampleRadius,
            width: sampleRadius * 2,
            height: sampleRadius * 2
        ).integral.intersection(CGRect(x: 0, y: 0, width: postRedactImage.width, height: postRedactImage.height))

        guard !srcRect.isNull, srcRect.width >= 2, srcRect.height >= 2,
              let patch = postRedactImage.cropping(to: srcRect)
        else { return }

        let circleRect = CGRect(x: center.x - radiusPx, y: center.y - radiusPx, width: radiusPx * 2, height: radiusPx * 2)
        let circlePath = CGPath(ellipseIn: circleRect, transform: nil)

        // Drop shadow
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 4 * scaleFactor),
            blur: 14 * scaleFactor,
            color: SRGBColor(r: 0, g: 0, b: 0, a: 0.42).cgColor
        )
        ctx.setFillColor(SRGBColor.white.cgColor)
        ctx.addPath(circlePath)
        ctx.fillPath()
        ctx.restoreGState()

        // Draw zoomed patch upright inside flipped ctx
        ctx.saveGState()
        ctx.addPath(circlePath)
        ctx.clip()
        ctx.translateBy(x: circleRect.minX, y: circleRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(patch, in: CGRect(origin: .zero, size: circleRect.size))
        ctx.restoreGState()

        // Crisp ring border
        ctx.saveGState()
        ctx.setStrokeColor(SRGBColor.white.cgColor)
        ctx.setLineWidth(max(2.0, 3.0 * scaleFactor))
        ctx.addPath(circlePath)
        ctx.strokePath()
        ctx.setStrokeColor(SRGBColor(r: 0, g: 0, b: 0, a: 0.25).cgColor)
        ctx.setLineWidth(max(1.0, scaleFactor))
        ctx.strokeEllipse(in: circleRect.insetBy(dx: -1.5 * scaleFactor, dy: -1.5 * scaleFactor))
        ctx.restoreGState()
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
