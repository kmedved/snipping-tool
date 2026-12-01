import CoreGraphics
import Foundation

public enum WindowCornerMask {
    /// Applies clean rounded-corner alpha masking from a live isolated window capture onto a
    /// frozen-frame window crop using `alpha_out = min(1, 8 * alpha_live)`.
    ///
    /// - Corner wallpaper wedges have `alpha_live == 0` -> cut cleanly to transparent (`0`).
    /// - Glass / vibrancy interior regions have partial alpha (e.g. `0.4–0.95`) -> clamped to
    ///   fully opaque (`255`) so the frozen RGB stays intact without see-through sidebars.
    /// - Returns `nil` if dimensions do not match (e.g. window resized/moved since freeze),
    ///   signaling the caller to fall back cleanly to the raw frozen crop.
    public static func applyCornerAlphaMask(
        frozenRGB: CGImage,
        liveAlphaSource: CGImage
    ) -> CGImage? {
        guard frozenRGB.width == liveAlphaSource.width,
              frozenRGB.height == liveAlphaSource.height,
              frozenRGB.width > 0,
              frozenRGB.height > 0
        else {
            return nil
        }

        guard let rgbBytes = ImageEncoder.rgba8Bytes(for: frozenRGB),
              let maskBytes = ImageEncoder.rgba8Bytes(for: liveAlphaSource)
        else {
            return nil
        }

        let width = frozenRGB.width
        let height = frozenRGB.height
        let pixelCount = width * height
        var outBytes = [UInt8](repeating: 0, count: pixelCount * 4)

        for p in 0..<pixelCount {
            let idx = p * 4
            let liveAlpha = Int(maskBytes[idx + 3])
            if liveAlpha == 0 {
                // Transparent rounded-corner wedge: leave RGBA = (0, 0, 0, 0)
                continue
            }
            let boostedAlpha = min(255, liveAlpha * 8)
            if boostedAlpha == 255 {
                outBytes[idx] = rgbBytes[idx]
                outBytes[idx + 1] = rgbBytes[idx + 1]
                outBytes[idx + 2] = rgbBytes[idx + 2]
                outBytes[idx + 3] = 255
            } else {
                // Premultiply smooth anti-aliased edge pixel
                outBytes[idx] = UInt8((Int(rgbBytes[idx]) * boostedAlpha + 127) / 255)
                outBytes[idx + 1] = UInt8((Int(rgbBytes[idx + 1]) * boostedAlpha + 127) / 255)
                outBytes[idx + 2] = UInt8((Int(rgbBytes[idx + 2]) * boostedAlpha + 127) / 255)
                outBytes[idx + 3] = UInt8(boostedAlpha)
            }
        }

        guard let provider = CGDataProvider(data: Data(outBytes) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
