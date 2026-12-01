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

    public enum CompositeDirection: Sendable {
        case right
        case below
    }

    /// Appends `addition` next to or below `primary` with a clean gap for before/after comparisons.
    public static func composite(
        primary: CGImage,
        addition: CGImage,
        direction: CompositeDirection,
        gapPx: Int = 16,
        backgroundColor: SRGBColor = SRGBColor(r: 0.12, g: 0.12, b: 0.14, a: 1.0)
    ) -> CGImage? {
        let outW: Int
        let outH: Int
        switch direction {
        case .right:
            outW = primary.width + gapPx + addition.width
            outH = max(primary.height, addition.height)
        case .below:
            outW = max(primary.width, addition.width)
            outH = primary.height + gapPx + addition.height
        }
        guard outW > 0, outH > 0 else { return nil }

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
            ctx.draw(addition, in: CGRect(x: primary.width + gapPx, y: outH - addition.height, width: addition.width, height: addition.height))
        case .below:
            ctx.draw(primary, in: CGRect(x: 0, y: outH - primary.height, width: primary.width, height: primary.height))
            ctx.draw(addition, in: CGRect(x: 0, y: 0, width: addition.width, height: addition.height))
        }
        return ctx.makeImage()
    }
}
