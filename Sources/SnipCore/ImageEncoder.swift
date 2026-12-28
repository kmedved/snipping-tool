import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ImageDiffResult: Equatable, Sendable {
    public let dimensionsMatch: Bool
    public let widthA: Int
    public let heightA: Int
    public let widthB: Int
    public let heightB: Int
    public let maxChannelDelta: Int
    public let meanChannelDelta: Double
    public let mismatchPixelCount: Int

    public init(
        dimensionsMatch: Bool,
        widthA: Int,
        heightA: Int,
        widthB: Int,
        heightB: Int,
        maxChannelDelta: Int,
        meanChannelDelta: Double,
        mismatchPixelCount: Int
    ) {
        self.dimensionsMatch = dimensionsMatch
        self.widthA = widthA
        self.heightA = heightA
        self.widthB = widthB
        self.heightB = heightB
        self.maxChannelDelta = maxChannelDelta
        self.meanChannelDelta = meanChannelDelta
        self.mismatchPixelCount = mismatchPixelCount
    }
}

public enum ImageEncoder {
    public static let sRGBColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    public static let maxSafeImageDimension: Int = 24_000
    public static let maxSafeImageBytes: Int = 256 * 1024 * 1024

    public static func isSafeBitmapSize(width: Int, height: Int) -> Bool {
        guard width >= 1, height >= 1,
              width <= maxSafeImageDimension,
              height <= maxSafeImageDimension
        else { return false }
        let (bytesPerRow, ov1) = width.multipliedReportingOverflow(by: 4)
        guard !ov1 else { return false }
        let (totalBytes, ov2) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !ov2 else { return false }
        return totalBytes <= maxSafeImageBytes
    }

    /// True color conversion into 8-bpc sRGB RGBA premultiplied-last bitmap.
    /// Also breaks any parent backing reference when called on a cropped image.
    public static func convertToSRGB(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Crops `pixelRect` (top-left origin in pixels) from `source` and copies it directly into a
    /// fresh standalone sRGB `CGImage` so the full-display frozen buffer can be released immediately.
    public static func cropAndConvertToSRGB(_ source: CGImage, pixelRect: DisplayPixelRect) -> CGImage? {
        let r = pixelRect.rect.integral
        let clamped = r.intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else { return nil }
        guard let cropped = source.cropping(to: clamped) else { return nil }
        return convertToSRGB(cropped)
    }

    /// Downscales a Retina sRGB image to 1x logical pixel dimensions (e.g., for Slack/Chrome/Docs).
    public static func downscaleTo1x(_ image: CGImage, scaleFactor: CGFloat) -> CGImage? {
        guard scaleFactor > 1.01 else { return image }
        let targetWidth = max(1, Int((CGFloat(image.width) / scaleFactor).rounded()))
        let targetHeight = max(1, Int((CGFloat(image.height) / scaleFactor).rounded()))
        return resize(image, width: targetWidth, height: targetHeight)
    }

    /// Resizes an sRGB image to exact pixel dimensions with high-quality interpolation.
    public static func resize(_ image: CGImage, width targetWidth: Int, height targetHeight: Int) -> CGImage? {
        guard isSafeBitmapSize(width: targetWidth, height: targetHeight) else { return nil }
        if image.width == targetWidth && image.height == targetHeight { return image }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return ctx.makeImage()
    }

    /// Encodes a CGImage as PNG with `pHYs` DPI metadata set to `72 * scaleFactor`.
    public static func encodePNG(_ image: CGImage, scaleFactor: CGFloat = 1.0) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let dpi = Double(72.0 * max(1.0, scaleFactor))
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Flattens alpha onto white and encodes as JPEG with DPI metadata.
    public static func encodeJPEG(_ image: CGImage, scaleFactor: CGFloat = 1.0, quality: Double = 0.92) -> Data? {
        guard let flattened = flattenOntoWhite(image) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let dpi = Double(72.0 * max(1.0, scaleFactor))
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(dest, flattened, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Encodes HEIC or AVIF (both keep transparency) with DPI metadata.
    public static func encodeModern(_ image: CGImage, type: UTType, scaleFactor: CGFloat = 1.0, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let dpi = Double(72.0 * max(1.0, scaleFactor))
        let props: [CFString: Any] = [
            // ImageIO fails outright on AVIF at exactly 1.0 (seen on macOS 27.3).
            kCGImageDestinationLossyCompressionQuality: min(quality, 0.99),
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Encodes a CGImage as TIFF with DPI metadata (used for explicit Save As TIFF).
    public static func encodeTIFF(_ image: CGImage, scaleFactor: CGFloat = 1.0) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.tiff.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let dpi = Double(72.0 * max(1.0, scaleFactor))
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Reads DPI width/height back from encoded image bytes via ImageIO.
    public static func readImageDPI(_ data: Data) -> (dpiWidth: Double, dpiHeight: Double)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyDPIWidth] as? Double,
              let h = props[kCGImagePropertyDPIHeight] as? Double
        else {
            return nil
        }
        return (w, h)
    }

    /// Decodes PNG/JPEG/TIFF data into a CGImage.
    public static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Flattens an image over opaque white in sRGB (needed for JPEG export of alpha snips).
    public static func flattenOntoWhite(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 1])!)
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    /// Atomically writes bytes via a temp file in the destination directory and rename/replace
    /// so partial writes and trailing overwritten bytes (CVE-2023-28303) can never occur.
    public static func writeAtomically(_ data: Data, to destinationURL: URL) throws {
        let dir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".snip-tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tempURL, options: [])
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    /// Renders raw RGBA8 sRGB bytes for pixel-exact comparison.
    public static func rgba8Bytes(for image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        guard isSafeBitmapSize(width: width, height: height) else { return nil }

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let ok = bytes.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: sRGBColorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  )
            else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes : nil
    }

    /// Compares two images in sRGB RGBA8 space (RGB channels; ignores alpha differences if opaque).
    public static func compareImages(_ a: CGImage, _ b: CGImage, tolerance: Int = 1) -> ImageDiffResult {
        guard a.width == b.width, a.height == b.height else {
            return ImageDiffResult(
                dimensionsMatch: false,
                widthA: a.width,
                heightA: a.height,
                widthB: b.width,
                heightB: b.height,
                maxChannelDelta: 255,
                meanChannelDelta: 255,
                mismatchPixelCount: max(a.width * a.height, b.width * b.height)
            )
        }
        guard let bytesA = rgba8Bytes(for: a), let bytesB = rgba8Bytes(for: b) else {
            return ImageDiffResult(
                dimensionsMatch: true,
                widthA: a.width,
                heightA: a.height,
                widthB: b.width,
                heightB: b.height,
                maxChannelDelta: 255,
                meanChannelDelta: 255,
                mismatchPixelCount: a.width * a.height
            )
        }

        let pixelCount = a.width * a.height
        var maxDelta = 0
        var totalDelta: Int64 = 0
        var mismatchPixels = 0

        for p in 0..<pixelCount {
            let base = p * 4
            let dr = abs(Int(bytesA[base]) - Int(bytesB[base]))
            let dg = abs(Int(bytesA[base + 1]) - Int(bytesB[base + 1]))
            let db = abs(Int(bytesA[base + 2]) - Int(bytesB[base + 2]))
            let da = abs(Int(bytesA[base + 3]) - Int(bytesB[base + 3]))
            let pixelMax = max(max(dr, dg), max(db, da))
            if pixelMax > maxDelta { maxDelta = pixelMax }
            if pixelMax > tolerance { mismatchPixels += 1 }
            totalDelta += Int64(dr + dg + db + da)
        }

        let mean = pixelCount > 0 ? Double(totalDelta) / Double(pixelCount * 4) : 0
        return ImageDiffResult(
            dimensionsMatch: true,
            widthA: a.width,
            heightA: a.height,
            widthB: b.width,
            heightB: b.height,
            maxChannelDelta: maxDelta,
            meanChannelDelta: mean,
            mismatchPixelCount: mismatchPixels
        )
    }

    /// Generates a deterministic synthetic sRGB test pattern image with solid color patches and
    /// 1-pixel alternating grids for verifying pixel-exact capture alignment and DPI round-trips.
    public static func makeTestPatternImage(width: Int, height: Int) -> CGImage? {
        guard width >= 16, height >= 16 else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        var bytes = [UInt8](repeating: 255, count: width * height * 4)

        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let r: UInt8
                let g: UInt8
                let b: UInt8
                if x < 2 || y < 2 || x >= width - 2 || y >= height - 2 {
                    // Crisp 2px magenta border catches 1px offset or crop bugs immediately.
                    r = 230; g = 25; b = 180
                } else if y < height / 2 && x < width / 2 {
                    // Top-left: solid sRGB red patch
                    r = 220; g = 48; b = 42
                } else if y < height / 2 && x >= width / 2 {
                    // Top-right: solid sRGB teal patch
                    r = 24; g = 168; b = 152
                } else if y >= height / 2 && x < width / 2 {
                    // Bottom-left: solid sRGB blue patch
                    r = 44; g = 104; b = 216
                } else {
                    // Bottom-right: 1-pixel checkerboard grid catches blurring / scale mismatch.
                    let isWhite = ((x + y) & 1) == 0
                    r = isWhite ? 240 : 30
                    g = isWhite ? 240 : 30
                    b = isWhite ? 240 : 30
                }
                bytes[idx] = r
                bytes[idx + 1] = g
                bytes[idx + 2] = b
                bytes[idx + 3] = 255
            }
        }

        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
