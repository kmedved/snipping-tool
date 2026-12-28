import Accelerate
import CoreGraphics
import CoreText
import Foundation

/// Single pure CoreGraphics renderer shared by the Editor canvas composite layer,
/// clipboard export, Save As, Auto-Save, Drag-Out, Share, Pin, and OCR.
/// Guarantees on-screen preview and exported bytes are bit-for-bit identical.
public enum DocumentRenderer {
    public static func backdropPaddingPx(forContentSize size: CGSize, scaleFactor: CGFloat, style: BackdropStyle) -> CGFloat {
        let minDim = min(size.width, size.height)
        let automatic = max(28 * scaleFactor, min(96 * scaleFactor, (minDim * 0.08).rounded()))
        return (automatic * max(0, style.padding)).rounded()
    }

    /// Every solid redaction rectangle, including the area around "redact everything except this" regions.
    static func solidRedactions(in document: SnipDocument, canvas: CGRect) -> [(CGRect, SRGBColor)] {
        var result: [(CGRect, SRGBColor)] = []
        var keeps: [CGRect] = []
        var outsideColor: SRGBColor?
        for ann in document.annotations {
            switch ann {
            case .redact(_, let rect, let color):
                result.append((rect.standardized.integral, color))
            case .redactOutside(_, let rect, let color):
                let r = rect.standardized
                let minX = r.minX.rounded(.up), minY = r.minY.rounded(.up)
                keeps.append(CGRect(
                    x: minX, y: minY,
                    width: max(0, r.maxX.rounded(.down) - minX), height: max(0, r.maxY.rounded(.down) - minY)
                ))
                outsideColor = outsideColor ?? color
            default:
                break
            }
        }
        if let outsideColor {
            result += complement(of: keeps, in: canvas).map { ($0, outsideColor) }
        }
        return result
    }

    /// Decomposes `bounds` minus the union of `keeps` into rectangles.
    static func complement(of keeps: [CGRect], in bounds: CGRect) -> [CGRect] {
        let ys = Set([bounds.minY, bounds.maxY] + keeps.flatMap { [$0.minY, $0.maxY] }.filter { $0 > bounds.minY && $0 < bounds.maxY }).sorted()
        var out: [CGRect] = []
        for (y0, y1) in zip(ys, ys.dropFirst()) {
            var x = bounds.minX
            let spans = keeps
                .filter { $0.minY <= y0 && $0.maxY >= y1 && $0.width > 0 }
                .map { (max(bounds.minX, $0.minX), min(bounds.maxX, $0.maxX)) }
                .filter { $0.0 < $0.1 }
                .sorted { $0.0 < $1.0 }
            for (x0, x1) in spans {
                if x0 > x { out.append(CGRect(x: x, y: y0, width: x0 - x, height: y1 - y0)) }
                x = max(x, x1)
            }
            if x < bounds.maxX { out.append(CGRect(x: x, y: y0, width: bounds.maxX - x, height: y1 - y0)) }
        }
        return out
    }

    /// Renders the content image (annotations + redactions + crop) without backdrop framing.
    public static func renderContent(_ document: SnipDocument) -> CGImage? {
        let base = document.baseImage
        let cropRect = document.contentRect.integral
        let outW = Int(cropRect.width)
        let outH = Int(cropRect.height)
        guard ImageEncoder.isSafeBitmapSize(width: outW, height: outH) else { return nil }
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

        // 2. Image layers become part of the picture, so pixelate, blur and redactions below all apply to them.
        for ann in document.annotations {
            if case .image(_, let rect, let layer) = ann {
                drawUpright(layer.cgImage, in: rect.standardized, ctx: ctx)
            }
        }

        // 2b. Pixelate & blur on a redaction-masked snapshot so regions straddling a redaction boundary
        //     NEVER leak averages of redacted pixels outside the black box.
        let redactions = solidRedactions(in: document, canvas: cropRect)
        let hasObscured = document.annotations.contains {
            switch $0 {
            case .pixelate, .blur: return true
            default: return false
            }
        }
        if hasObscured, let snapshot = ctx.makeImage() {
            let localRedactions = redactions.map { ($0.0.offsetBy(dx: -cropRect.minX, dy: -cropRect.minY), $0.1) }
            let source = redactions.isEmpty ? snapshot : (makeRedactionMaskedBase(snapshot, redactions: localRedactions) ?? snapshot)
            for ann in document.annotations {
                switch ann {
                case .pixelate(_, let rect, let blockSizePx):
                    drawPixelated(rect: rect.standardized, blockSizePx: blockSizePx, from: source, canvasOrigin: cropRect.origin, in: ctx)
                case .blur(_, let rect, let radiusPx):
                    drawBlurred(rect: rect.standardized, radiusPx: radiusPx, from: source, canvasOrigin: cropRect.origin, in: ctx)
                default:
                    break
                }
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
            case .shape(_, let kind, let start, let end, let color, let width, let fill):
                drawShape(
                    kind: kind,
                    start: start,
                    end: end,
                    color: color,
                    lineWidth: width,
                    fill: fill,
                    scaleFactor: document.scaleFactor,
                    in: ctx
                )
            case .text(_, let origin, let text, let color, let fontSizePx, let background):
                drawText(text, at: origin, color: color, fontSizePx: fontSizePx, background: background, in: ctx)
            case .counter(_, let center, let number, let color, let radiusPx):
                drawCounter(number: number, center: center, color: color, radiusPx: radiusPx, scaleFactor: document.scaleFactor, in: ctx)
            case .highlighter, .pixelate, .blur, .spotlight, .magnifier, .redact, .redactOutside, .image:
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
        guard document.backdrop.isVisible else { return content }
        return applyBackdrop(document.backdrop, to: content, scaleFactor: document.scaleFactor)
    }

    private struct BackdropCacheKey: Hashable {
        let style: BackdropStyle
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
        style: BackdropStyle,
        contentSize: CGSize,
        pad: CGFloat,
        outW: Int,
        outH: Int,
        cornerRadius: CGFloat,
        scaleFactor: CGFloat
    ) -> CGImage? {
        let key = BackdropCacheKey(
            style: style,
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

        let (c1, c2) = style.gradientColors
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
        let shadowStrength = max(0, CGFloat(style.shadow))
        if shadowStrength > 0, let shadowCtx = CGContext(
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
                offset: CGSize(width: 0, height: -10 * scaleFactor * sy * shadowStrength),
                blur: 28 * scaleFactor * min(sx, sy) * shadowStrength,
                color: SRGBColor(r: 0, g: 0, b: 0, a: min(0.7, 0.38 * Double(shadowStrength.squareRoot()))).cgColor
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

    private static func applyBackdrop(_ style: BackdropStyle, to content: CGImage, scaleFactor: CGFloat) -> CGImage? {
        let contentSize = CGSize(width: content.width, height: content.height)
        let pad = backdropPaddingPx(forContentSize: contentSize, scaleFactor: scaleFactor, style: style)
        let outW = Int((contentSize.width + pad * 2).rounded())
        let outH = Int((contentSize.height + pad * 2).rounded())
        let cardRect = CGRect(x: pad, y: pad, width: contentSize.width, height: contentSize.height)
        let cornerRadius = min(CGFloat(max(0, style.cornerRadiusPt)) * scaleFactor, min(contentSize.width, contentSize.height) * 0.25)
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
            style: style,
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

    /// The part of an image layer inside `visible` (whole pixels), exactly as the document renders it.
    static func renderVisiblePart(of image: CGImage, in rect: CGRect, visible: CGRect) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: Int(visible.width),
            height: Int(visible.height),
            bitsPerComponent: 8,
            bytesPerRow: Int(visible.width) * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.translateBy(x: 0, y: visible.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -visible.minX, y: -visible.minY)
        drawUpright(image, in: rect, ctx: ctx)
        return ctx.makeImage()
    }

    /// Draws `image` upright into `rect` of the flipped (top-left origin) document context.
    private static func drawUpright(_ image: CGImage, in rect: CGRect, ctx: CGContext, blendMode: CGBlendMode = .normal) {
        ctx.saveGState()
        ctx.setBlendMode(blendMode)
        ctx.interpolationQuality = CGFloat(image.width) == rect.width && CGFloat(image.height) == rect.height ? .none : .high
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    /// Triple box blur (a close Gaussian approximation) limited to pixels inside `rect`.
    private static func drawBlurred(rect: CGRect, radiusPx: CGFloat, from source: CGImage, canvasOrigin: CGPoint, in ctx: CGContext) {
        let local = rect.integral.offsetBy(dx: -canvasOrigin.x, dy: -canvasOrigin.y)
            .intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard !local.isNull, local.width >= 2, local.height >= 2,
              let sub = source.cropping(to: local),
              var bytes = ImageEncoder.rgba8Bytes(for: sub)
        else { return }
        let w = Int(local.width)
        let h = Int(local.height)
        let kernel = UInt32(max(3, Int((radiusPx * 2).rounded()))) | 1
        var scratch = [UInt8](repeating: 0, count: bytes.count)
        bytes.withUnsafeMutableBytes { a in
            scratch.withUnsafeMutableBytes { b in
                var src = vImage_Buffer(data: a.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                var dst = vImage_Buffer(data: b.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                for _ in 0..<3 {
                    vImageBoxConvolve_ARGB8888(&src, &dst, nil, 0, 0, kernel, kernel, nil, vImage_Flags(kvImageEdgeExtend))
                    swap(&src, &dst)
                }
            }
        }
        // Three passes end with the result in `scratch`.
        guard let provider = CGDataProvider(data: Data(scratch) as CFData),
              let blurred = CGImage(
                  width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                  space: ImageEncoder.sRGBColorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              )
        else { return }
        drawUpright(blurred, in: local.offsetBy(dx: canvasOrigin.x, dy: canvasOrigin.y), ctx: ctx, blendMode: .copy)
    }

    private static func drawPixelated(rect: CGRect, blockSizePx: CGFloat, from source: CGImage, canvasOrigin: CGPoint, in ctx: CGContext) {
        let region = rect.integral.offsetBy(dx: -canvasOrigin.x, dy: -canvasOrigin.y)
        let clamped = region.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard !clamped.isNull, clamped.width >= 2, clamped.height >= 2 else { return }
        guard let sub = source.cropping(to: clamped),
              let bytes = ImageEncoder.rgba8Bytes(for: sub)
        else { return }

        let w = Int(clamped.width)
        let h = Int(clamped.height)
        // Enforce a meaningful privacy floor proportional to small/large regions while respecting slider choice.
        let block = max(6, Int(blockSizePx.rounded()))
        // Keep the block grid anchored to the region itself so cropping never shifts the pattern.
        let phaseX = Int(clamped.minX - region.minX) % block
        let phaseY = Int(clamped.minY - region.minY) % block

        ctx.saveGState()
        // Use `.copy` so translucent blocks completely overwrite original pixels rather than blending over detail.
        ctx.setBlendMode(.copy)
        var y = 0
        while y < h {
            let bh = min(block - (y == 0 ? phaseY : 0), h - y)
            var x = 0
            while x < w {
                let bw = min(block - (x == 0 ? phaseX : 0), w - x)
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
                ctx.fill(CGRect(
                    x: canvasOrigin.x + clamped.minX + CGFloat(x),
                    y: canvasOrigin.y + clamped.minY + CGFloat(y),
                    width: CGFloat(bw),
                    height: CGFloat(bh)
                ))
                x += bw
            }
            y += bh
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
        fill: SRGBColor?,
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
            guard let head = StrokeGeometry.arrowHead(start: start, end: end, lineWidthPx: lineWidth, scaleFactor: scaleFactor) else {
                ctx.restoreGState()
                return
            }
            ctx.move(to: start)
            ctx.addLine(to: head.shaftEnd)
            ctx.strokePath()

            ctx.beginPath()
            ctx.move(to: head.tip)
            ctx.addLine(to: head.left)
            ctx.addLine(to: head.right)
            ctx.closePath()
            ctx.fillPath()

        case .rectangle:
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            if let fill {
                ctx.setFillColor(fill.cgColor)
                ctx.fill(rect)
            }
            if fill != color {
                ctx.stroke(rect)
            }

        case .ellipse:
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            if let fill {
                ctx.setFillColor(fill.cgColor)
                ctx.fillEllipse(in: rect)
            }
            if fill != color {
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
        background: TextBackground,
        in ctx: CGContext
    ) {
        guard !text.isEmpty else { return }
        let font = TextLayoutHelper.makeFont(sizePx: fontSizePx)
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        let lineHeight = ceil(ascent + descent + leading)
        let lines = text.components(separatedBy: "\n")

        if background != .none {
            let measured = TextLayoutHelper.measure(text: text, fontSizePx: fontSizePx)
            let pad = max(6, fontSizePx * 0.25)
            let bgRect = CGRect(
                x: origin.x - pad,
                y: origin.y - pad,
                width: measured.width + pad * 2,
                height: measured.height + pad * 2
            )
            let bgColor: SRGBColor
            if case .color(let custom) = background {
                bgColor = custom
            } else {
                bgColor = color.luma > 0.55
                    ? SRGBColor(r: 0.08, g: 0.08, b: 0.10, a: 0.82)
                    : SRGBColor(r: 1.0, g: 1.0, b: 1.0, a: 0.88)
            }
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
