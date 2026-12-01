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

        // 2. Pixelate regions on a redaction-masked copy of base so blocks straddling a redaction
        //    boundary NEVER leak averages of redacted pixels outside the black box.
        let pixelates = document.annotations.compactMap { ann -> (CGRect, CGFloat)? in
            if case .pixelate(_, let rect, let blockSizePx) = ann {
                return (rect.standardized, blockSizePx)
            }
            return nil
        }
        let redactions = document.annotations.compactMap { ann -> (CGRect, SRGBColor)? in
            if case .redact(_, let rect, let color) = ann {
                return (rect.standardized.integral, color)
            }
            return nil
        }
        if !pixelates.isEmpty {
            let pixelateSource: CGImage
            if !redactions.isEmpty, let masked = makeRedactionMaskedBase(base, redactions: redactions) {
                pixelateSource = masked
            } else {
                pixelateSource = base
            }
            for (rect, blockSizePx) in pixelates {
                drawPixelated(rect: rect, blockSizePx: blockSizePx, from: pixelateSource, in: ctx)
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

        // 4. Spotlight dimming layer (dims everything outside the true union of spotlight rects).
        let spotlights = document.annotations.compactMap { ann -> CGRect? in
            if case .spotlight(_, let rect) = ann { return rect.standardized }
            return nil
        }
        if !spotlights.isEmpty {
            ctx.saveGState()
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.setFillColor(SRGBColor(r: 0, g: 0, b: 0, a: 0.48).cgColor)
            ctx.fill(cropRect)

            // Draw subtle crisp outer rim around the union by stroking before clearing interiors.
            ctx.setStrokeColor(SRGBColor(r: 1, g: 1, b: 1, a: 0.42).cgColor)
            ctx.setLineWidth(max(2, document.scaleFactor * 2))
            for r in spotlights {
                ctx.stroke(r)
            }

            // Clear every spotlight rect so overlapping regions stay 100% bright (true union, not XOR).
            ctx.setBlendMode(.clear)
            for r in spotlights {
                ctx.fill(r)
            }
            ctx.endTransparencyLayer()
            ctx.restoreGState()
        }

        // 5. Pen, Shapes, Text, and Step Counters in creation order.
        for ann in document.annotations {
            switch ann {
            case .pen(_, let pts, let color, let width):
                drawStroke(pts, color: color, lineWidth: width, cap: .round, in: ctx)
            case .shape(_, let kind, let start, let end, let color, let width, let filled):
                drawShape(
                    kind: kind,
                    start: start,
                    end: end,
                    color: color,
                    lineWidth: width,
                    filled: filled,
                    scaleFactor: document.scaleFactor,
                    in: ctx
                )
            case .text(_, let origin, let text, let color, let fontSizePx, let hasBackdrop):
                drawText(text, at: origin, color: color, fontSizePx: fontSizePx, hasBackdrop: hasBackdrop, in: ctx)
            case .counter(_, let center, let number, let color, let radiusPx):
                drawCounter(number: number, center: center, color: color, radiusPx: radiusPx, scaleFactor: document.scaleFactor, in: ctx)
            case .highlighter, .pixelate, .spotlight, .magnifier, .redact:
                break
            }
        }

        // 6. Solid Opaque Pixel-Aligned Redactions drawn BEFORE Magnifiers so magnifier sampling NEVER leaks redacted pixels.
        for (rect, color) in redactions {
            ctx.saveGState()
            ctx.setBlendMode(.copy)
            ctx.setAlpha(1.0)
            ctx.setFillColor(SRGBColor(r: color.r, g: color.g, b: color.b, a: 1.0).cgColor)
            ctx.fill(rect)
            ctx.restoreGState()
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

        // Re-assert pixel-aligned solid redactions on top if any magnifier overlapped a redaction edge.
        if !magnifiers.isEmpty {
            for (rect, color) in redactions {
                ctx.saveGState()
                ctx.setBlendMode(.copy)
                ctx.setAlpha(1.0)
                ctx.setFillColor(SRGBColor(r: color.r, g: color.g, b: color.b, a: 1.0).cgColor)
                ctx.fill(rect)
                ctx.restoreGState()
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

    private struct BackdropCacheKey: Hashable {
        let preset: BackdropPreset
        let contentWidth: Int
        let contentHeight: Int
        let scaleKey: Int
    }

    private final class BackdropFrameCache: @unchecked Sendable {
        static let shared = BackdropFrameCache()
        private let lock = NSLock()
        private var entries: [(key: BackdropCacheKey, image: CGImage, bytes: Int)] = []
        private let maxTotalBytes = 128 * 1024 * 1024

        func image(for key: BackdropCacheKey) -> CGImage? {
            lock.lock()
            defer { lock.unlock() }
            guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let item = entries.remove(at: idx)
            entries.append(item)
            return item.image
        }

        func store(_ image: CGImage, for key: BackdropCacheKey) {
            let bytes = image.width * image.height * 4
            guard bytes <= maxTotalBytes else { return }
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll { $0.key == key }
            entries.append((key: key, image: image, bytes: bytes))
            var total = entries.reduce(0) { $0 + $1.bytes }
            while entries.count > 2 || total > maxTotalBytes {
                let removed = entries.removeFirst()
                total -= removed.bytes
            }
        }
    }

    private static func makeBackdropBackground(
        preset: BackdropPreset,
        contentSize: CGSize,
        pad: CGFloat,
        outW: Int,
        outH: Int,
        cornerRadius: CGFloat,
        scaleFactor: CGFloat
    ) -> CGImage? {
        let key = BackdropCacheKey(
            preset: preset,
            contentWidth: Int(contentSize.width),
            contentHeight: Int(contentSize.height),
            scaleKey: Int((scaleFactor * 100).rounded())
        )
        if let cached = BackdropFrameCache.shared.image(for: key) {
            return cached
        }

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

        // Render the large soft drop shadow at 1/4 resolution (~16x faster Gaussian blur on 5K
        // canvases while visually indistinguishable for a 28pt blur), then composite smoothly.
        let downscale: CGFloat = max(outW, outH) >= 1200 ? 0.25 : 0.5
        let sw = max(8, Int((CGFloat(outW) * downscale).rounded()))
        let sh = max(8, Int((CGFloat(outH) * downscale).rounded()))
        if let shadowCtx = CGContext(
            data: nil,
            width: sw,
            height: sh,
            bitsPerComponent: 8,
            bytesPerRow: sw * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) {
            let sx = CGFloat(sw) / CGFloat(outW)
            let sy = CGFloat(sh) / CGFloat(outH)
            let scaledCard = CGRect(x: pad * sx, y: pad * sy, width: contentSize.width * sx, height: contentSize.height * sy)
            let scaledCorner = cornerRadius * min(sx, sy)
            let scaledPath = CGPath(roundedRect: scaledCard, cornerWidth: scaledCorner, cornerHeight: scaledCorner, transform: nil)
            shadowCtx.setShadow(
                offset: CGSize(width: 0, height: -10 * scaleFactor * sy),
                blur: 28 * scaleFactor * min(sx, sy),
                color: SRGBColor(r: 0, g: 0, b: 0, a: 0.38).cgColor
            )
            shadowCtx.setFillColor(SRGBColor.black.cgColor)
            shadowCtx.addPath(scaledPath)
            shadowCtx.fillPath()
            if let shadowImg = shadowCtx.makeImage() {
                ctx.saveGState()
                ctx.interpolationQuality = .medium
                ctx.draw(shadowImg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
                ctx.restoreGState()
            }
        }

        guard let frame = ctx.makeImage() else { return nil }
        BackdropFrameCache.shared.store(frame, for: key)
        return frame
    }

    private static func applyBackdrop(_ preset: BackdropPreset, to content: CGImage, scaleFactor: CGFloat) -> CGImage? {
        let contentSize = CGSize(width: content.width, height: content.height)
        let pad = backdropPaddingPx(forContentSize: contentSize, scaleFactor: scaleFactor)
        let outW = Int((contentSize.width + pad * 2).rounded())
        let outH = Int((contentSize.height + pad * 2).rounded())
        let cardRect = CGRect(x: pad, y: pad, width: contentSize.width, height: contentSize.height)
        let cornerRadius = min(14 * scaleFactor, min(contentSize.width, contentSize.height) * 0.12)
        let roundedPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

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

        if let bg = makeBackdropBackground(
            preset: preset,
            contentSize: contentSize,
            pad: pad,
            outW: outW,
            outH: outH,
            cornerRadius: cornerRadius,
            scaleFactor: scaleFactor
        ) {
            ctx.saveGState()
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(bg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            ctx.restoreGState()
        }

        // Draw screenshot clipped to rounded corners (1:1 pixel copy — no unnecessary resampling)
        ctx.saveGState()
        ctx.addPath(roundedPath)
        ctx.clip()
        ctx.interpolationQuality = .none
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

    private static func makeRedactionMaskedBase(_ base: CGImage, redactions: [(CGRect, SRGBColor)]) -> CGImage? {
        let w = base.width
        let h = base.height
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .none
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.setBlendMode(.copy)
        for (rect, color) in redactions {
            ctx.setFillColor(SRGBColor(r: color.r, g: color.g, b: color.b, a: 1.0).cgColor)
            ctx.fill(rect)
        }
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
        // Enforce a meaningful privacy floor proportional to small/large regions while respecting slider choice.
        let block = max(6, Int(blockSizePx.rounded()))

        ctx.saveGState()
        // Use `.copy` so translucent blocks completely overwrite original pixels rather than blending over detail.
        ctx.setBlendMode(.copy)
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
                let avgA = Double(sumA) / Double(count * 255)
                let avg: SRGBColor
                if sumA > 0 {
                    // `bytes` are premultiplied RGBA; un-premultiply so CGColor preserves true straight color & alpha.
                    avg = SRGBColor(
                        r: Double(sumR) / Double(sumA),
                        g: Double(sumG) / Double(sumA),
                        b: Double(sumB) / Double(sumA),
                        a: avgA
                    )
                } else {
                    avg = SRGBColor(r: 0, g: 0, b: 0, a: 0)
                }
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
        let font = TextLayoutHelper.makeRoundedBoldFont(sizePx: fontSize)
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
        let effectiveZoom = max(1.2, zoom)
        let sampleRadius = max(6, radiusPx / effectiveZoom)
        let desiredSrc = CGRect(
            x: localCenterX - sampleRadius,
            y: localCenterY - sampleRadius,
            width: sampleRadius * 2,
            height: sampleRadius * 2
        )
        let imgBounds = CGRect(x: 0, y: 0, width: postRedactImage.width, height: postRedactImage.height)
        let srcRect = desiredSrc.integral.intersection(imgBounds)

        guard !srcRect.isNull, srcRect.width >= 1, srcRect.height >= 1,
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
        ctx.setFillColor(SRGBColor(r: 0.11, g: 0.11, b: 0.13, a: 1.0).cgColor)
        ctx.addPath(circlePath)
        ctx.fillPath()
        ctx.restoreGState()

        // Draw zoomed patch upright inside flipped ctx while keeping the center geometrically anchored
        // to `center` even when `desiredSrc` overhangs an image or crop edge (no stretching/shifting!).
        let scaleX = circleRect.width / desiredSrc.width
        let scaleY = circleRect.height / desiredSrc.height
        let destRect = CGRect(
            x: (srcRect.minX - desiredSrc.minX) * scaleX,
            y: (desiredSrc.maxY - srcRect.maxY) * scaleY,
            width: srcRect.width * scaleX,
            height: srcRect.height * scaleY
        )

        ctx.saveGState()
        ctx.addPath(circlePath)
        ctx.clip()
        ctx.translateBy(x: circleRect.minX, y: circleRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = effectiveZoom >= 2.5 ? .none : .high
        ctx.draw(patch, in: destRect)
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
        scaleFactor: CGFloat,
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
            let headLength = StrokeGeometry.arrowHeadLength(
                lineWidthPx: lineWidth,
                lengthPx: length,
                scaleFactor: scaleFactor
            )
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
