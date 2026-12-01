import CoreGraphics
import Foundation

public enum FreeformMask {
    /// Extracts a transparent sRGB `CGImage` clipped to the user's lasso path using the nonzero
    /// winding rule (so self-intersecting / figure-8 lassos do not punch holes).
    public static func extractFreeformSnip(
        from source: CGImage,
        localFlippedPoints: [CGPoint],
        display: DisplayGeometry
    ) -> CGImage? {
        guard localFlippedPoints.count >= 3 else { return nil }

        // Convert display-local top-left points into DisplayPixel coordinates (top-left origin).
        let scale = display.scaleFactor
        let maxW = CGFloat(source.width)
        let maxH = CGFloat(source.height)

        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude

        var pixelPoints: [CGPoint] = []
        pixelPoints.reserveCapacity(localFlippedPoints.count)

        for pt in localFlippedPoints {
            let px = max(0, min(maxW, pt.x * scale))
            let py = max(0, min(maxH, pt.y * scale))
            pixelPoints.append(CGPoint(x: px, y: py))
            if px < minX { minX = px }
            if py < minY { minY = py }
            if px > maxX { maxX = px }
            if py > maxY { maxY = py }
        }

        let bx = floor(minX)
        let by = floor(minY)
        let bw = Int(ceil(maxX) - bx)
        let bh = Int(ceil(maxY) - by)
        guard bw >= 4, bh >= 4 else { return nil }

        let cropRect = CGRect(x: bx, y: by, width: CGFloat(bw), height: CGFloat(bh))
        guard let croppedSource = source.cropping(to: cropRect) else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: bw,
            height: bh,
            bitsPerComponent: 8,
            bytesPerRow: bw * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        // CGContext has bottom-left origin; flip Y to match top-left DisplayPixel points for the clip path.
        let path = CGMutablePath()
        let first = pixelPoints[0]
        path.move(to: CGPoint(x: first.x - bx, y: CGFloat(bh) - (first.y - by)))
        for pt in pixelPoints.dropFirst() {
            path.addLine(to: CGPoint(x: pt.x - bx, y: CGFloat(bh) - (pt.y - by)))
        }
        path.closeSubpath()

        ctx.addPath(path)
        ctx.clip(using: .winding)
        ctx.interpolationQuality = .none
        ctx.draw(croppedSource, in: CGRect(x: 0, y: 0, width: bw, height: bh))
        return ctx.makeImage()
    }
}
