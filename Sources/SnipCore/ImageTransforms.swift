import CoreGraphics
import Foundation

public enum ImageTransforms {
    /// Removes a horizontal band `[minY, maxY)` (top-left pixel coordinates) and stitches the top
    /// and bottom portions seamlessly together.
    public static func cutOutHorizontalStrip(from image: CGImage, minY: Int, maxY: Int) -> CGImage? {
        let w = image.width
        let h = image.height
        let y0 = max(0, min(h, minY))
        let y1 = max(y0, min(h, maxY))
        let removed = y1 - y0
        let newH = h - removed
        guard removed > 0, newH >= 2, w >= 1 else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .none

        // Top portion [0, y0) -> placed at top of output (CG y: [newH - y0, newH))
        if y0 > 0, let topPart = image.cropping(to: CGRect(x: 0, y: 0, width: w, height: y0)) {
            ctx.draw(topPart, in: CGRect(x: 0, y: newH - y0, width: w, height: y0))
        }
        // Bottom portion [y1, h) -> placed at bottom of output (CG y: [0, h - y1))
        let bottomH = h - y1
        if bottomH > 0, let bottomPart = image.cropping(to: CGRect(x: 0, y: y1, width: w, height: bottomH)) {
            ctx.draw(bottomPart, in: CGRect(x: 0, y: 0, width: w, height: bottomH))
        }
        return ctx.makeImage()
    }

    /// Removes a vertical band `[minX, maxX)` (top-left pixel coordinates) and stitches the left
    /// and right portions seamlessly together.
    public static func cutOutVerticalStrip(from image: CGImage, minX: Int, maxX: Int) -> CGImage? {
        let w = image.width
        let h = image.height
        let x0 = max(0, min(w, minX))
        let x1 = max(x0, min(w, maxX))
        let removed = x1 - x0
        let newW = w - removed
        guard removed > 0, newW >= 2, h >= 1 else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: newW * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .none

        if x0 > 0, let leftPart = image.cropping(to: CGRect(x: 0, y: 0, width: x0, height: h)) {
            ctx.draw(leftPart, in: CGRect(x: 0, y: 0, width: x0, height: h))
        }
        let rightW = w - x1
        if rightW > 0, let rightPart = image.cropping(to: CGRect(x: x1, y: 0, width: rightW, height: h)) {
            ctx.draw(rightPart, in: CGRect(x: x0, y: 0, width: rightW, height: h))
        }
        return ctx.makeImage()
    }

    public enum Orientation: Sendable {
        case rotateLeft
        case rotateRight
        case flipHorizontal
        case flipVertical
    }

    /// Lossless quarter-turn rotation or mirror.
    public static func reorient(_ image: CGImage, _ orientation: Orientation) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let turned = orientation == .rotateLeft || orientation == .rotateRight
        let outW = turned ? image.height : image.width
        let outH = turned ? image.width : image.height
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .none
        switch orientation {
        case .rotateLeft:
            ctx.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0))
        case .rotateRight:
            ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w))
        case .flipHorizontal:
            ctx.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0))
        case .flipVertical:
            ctx.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h))
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    public enum CompositeDirection: Sendable {
        case right
        case below
    }

    /// Appends `addition` next to or below `primary` with a clean gap for before/after comparisons.
    /// Automatically normalizes `addition` to `primaryScale` when combining captures from mixed-DPI displays.
    public static func composite(
        primary: CGImage,
        addition: CGImage,
        direction: CompositeDirection,
        gapPx: Int = 16,
        backgroundColor: SRGBColor = SRGBColor(r: 0.12, g: 0.12, b: 0.14, a: 1.0),
        primaryScale: CGFloat = 1.0,
        additionScale: CGFloat = 1.0
    ) -> CGImage? {
        let normalizedAddition: CGImage
        let ratio = max(0.25, min(4.0, primaryScale / max(0.5, additionScale)))
        if abs(ratio - 1.0) > 0.05 {
            let scaledW = max(1, Int((CGFloat(addition.width) * ratio).rounded()))
            let scaledH = max(1, Int((CGFloat(addition.height) * ratio).rounded()))
            normalizedAddition = ImageEncoder.resize(addition, width: scaledW, height: scaledH) ?? addition
        } else {
            normalizedAddition = addition
        }

        let safeGap = max(0, gapPx)
        let outW: Int
        let outH: Int
        switch direction {
        case .right:
            let (sumW, ovW) = primary.width.addingReportingOverflow(safeGap)
            guard !ovW else { return nil }
            let (finalW, ovW2) = sumW.addingReportingOverflow(normalizedAddition.width)
            guard !ovW2 else { return nil }
            outW = finalW
            outH = max(primary.height, normalizedAddition.height)
        case .below:
            outW = max(primary.width, normalizedAddition.width)
            let (sumH, ovH) = primary.height.addingReportingOverflow(safeGap)
            guard !ovH else { return nil }
            let (finalH, ovH2) = sumH.addingReportingOverflow(normalizedAddition.height)
            guard !ovH2 else { return nil }
            outH = finalH
        }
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
        ) else { return nil }

        ctx.setFillColor(backgroundColor.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        ctx.interpolationQuality = .none

        switch direction {
        case .right:
            // Top-align both images (CG origin is bottom-left)
            ctx.draw(primary, in: CGRect(x: 0, y: outH - primary.height, width: primary.width, height: primary.height))
            ctx.draw(normalizedAddition, in: CGRect(x: primary.width + safeGap, y: outH - normalizedAddition.height, width: normalizedAddition.width, height: normalizedAddition.height))
        case .below:
            ctx.draw(primary, in: CGRect(x: 0, y: outH - primary.height, width: primary.width, height: primary.height))
            ctx.draw(normalizedAddition, in: CGRect(x: 0, y: 0, width: normalizedAddition.width, height: normalizedAddition.height))
        }
        return ctx.makeImage()
    }
}
