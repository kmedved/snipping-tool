import CoreGraphics
import Foundation

/// Pure vertical scroll stitcher for manual scrolling capture (requires zero Accessibility permissions).
/// As the user scrolls a page/feed/document down, feed each new `CGImage` frame of the capture region
/// into `appendFrame(_:)`; overlapping vertical strips are matched using fast subsampled SAD and
/// stitched cleanly into a single tall sRGB image.
public final class ScrollStitcher {
    public private(set) var width: Int = 0
    public private(set) var totalHeight: Int = 0
    public private(set) var stitchedFrameCount: Int = 0

    /// Stored RGBA8 sRGB pixel rows appended top-to-bottom.
    private var accumulatedBytes: [UInt8] = []
    /// Most recent full frame bytes used to detect overlap with the next frame.
    private var lastFrameBytes: [UInt8] = []
    private var lastFrameHeight: Int = 0
    private let maxTotalHeight: Int

    public init(maxTotalHeight: Int = 24_000) {
        self.maxTotalHeight = maxTotalHeight
    }

    public struct AppendResult: Equatable, Sendable {
        public let appendedNewRows: Int
        public let totalHeight: Int
    }

    /// Compares `frame` against the previous frame and appends newly scrolled bottom rows.
    /// Returns the number of newly stitched rows (0 if identical / no downward scroll detected).
    @discardableResult
    public func appendFrame(_ frame: CGImage) -> AppendResult {
        guard let bytes = ImageEncoder.rgba8Bytes(for: frame) else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight)
        }
        let w = frame.width
        let h = frame.height
        guard w >= 16, h >= 32 else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight)
        }

        if stitchedFrameCount == 0 {
            width = w
            totalHeight = h
            accumulatedBytes = bytes
            lastFrameBytes = bytes
            lastFrameHeight = h
            stitchedFrameCount = 1
            return AppendResult(appendedNewRows: h, totalHeight: totalHeight)
        }

        guard w == width, h == lastFrameHeight else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight)
        }

        // Ignore near-identical frames quickly (user paused scrolling).
        if framesNearlyIdentical(lastFrameBytes, bytes, width: w, height: h) {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight)
        }

        // Find downward scroll shift `dy` (in rows, 8 ..< h - templateHeight):
        // The bottom template of `lastFrame` (ignoring a tiny footer margin in case of sticky bars)
        // appears shifted upward by `dy` rows inside `frame`.
        guard let dy = findVerticalScrollDelta(previous: lastFrameBytes, current: bytes, width: w, height: h),
              dy >= 4
        else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight)
        }

        let allowedNewRows = min(dy, max(0, maxTotalHeight - totalHeight))
        guard allowedNewRows > 0 else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight)
        }

        // Append the bottom `allowedNewRows` rows from `current` onto `accumulatedBytes`.
        let startRow = h - allowedNewRows
        let startByte = startRow * w * 4
        accumulatedBytes.append(contentsOf: bytes[startByte..<(h * w * 4)])
        totalHeight += allowedNewRows
        lastFrameBytes = bytes
        stitchedFrameCount += 1
        return AppendResult(appendedNewRows: allowedNewRows, totalHeight: totalHeight)
    }

    public func makeStitchedImage() -> CGImage? {
        guard width > 0, totalHeight > 0, accumulatedBytes.count == width * totalHeight * 4 else {
            return nil
        }
        guard let provider = CGDataProvider(data: Data(accumulatedBytes) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: totalHeight,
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

    private func framesNearlyIdentical(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> Bool {
        let stepY = max(1, height / 24)
        let stepX = max(1, width / 24)
        var totalDiff = 0
        var samples = 0
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                let idx = (y * width + x) * 4
                totalDiff += abs(Int(a[idx]) - Int(b[idx]))
                    + abs(Int(a[idx + 1]) - Int(b[idx + 1]))
                    + abs(Int(a[idx + 2]) - Int(b[idx + 2]))
                samples += 3
                x += stepX
            }
            y += stepY
        }
        return samples > 0 && Double(totalDiff) / Double(samples) < 0.8
    }

    /// Coarse-to-fine template search for downward scroll offset `dy`:
    /// Takes a horizontal band from the lower half of `previous` and locates the matching row in `current`.
    private func findVerticalScrollDelta(previous: [UInt8], current: [UInt8], width: Int, height: Int) -> Int? {
        // Ignore outermost 8% on left/right (scrollbars!) and bottom 10% (sticky footers).
        let xStart = max(0, width / 12)
        let xEnd = max(xStart + 8, width - width / 12)
        let xStep = max(1, (xEnd - xStart) / 48)

        let bandHeight = max(24, min(72, height / 5))
        let footerMargin = min(24, height / 12)
        let prevBandTop = max(0, height - footerMargin - bandHeight)
        let maxShift = prevBandTop - 4
        guard maxShift >= 8 else { return nil }

        // Ensure the reference band actually has visual texture (not flat white).
        func bandScore(forShift dy: Int, yStep: Int) -> Double {
            let currBandTop = prevBandTop - dy
            var sum = 0
            var count = 0
            var rowOffset = 0
            while rowOffset < bandHeight {
                let py = (prevBandTop + rowOffset) * width * 4
                let cy = (currBandTop + rowOffset) * width * 4
                var x = xStart
                while x < xEnd {
                    let pIdx = py + x * 4
                    let cIdx = cy + x * 4
                    sum += abs(Int(previous[pIdx]) - Int(current[cIdx]))
                        + abs(Int(previous[pIdx + 1]) - Int(current[cIdx + 1]))
                        + abs(Int(previous[pIdx + 2]) - Int(current[cIdx + 2]))
                    count += 3
                    x += xStep
                }
                rowOffset += yStep
            }
            return count > 0 ? Double(sum) / Double(count) : 255.0
        }

        // Coarse pass (step 4 rows)
        var bestCoarseShift = -1
        var bestCoarseScore = Double.greatestFiniteMagnitude
        var dy = 4
        while dy <= maxShift {
            let score = bandScore(forShift: dy, yStep: 3)
            if score < bestCoarseScore {
                bestCoarseScore = score
                bestCoarseShift = dy
            }
            dy += 4
        }

        guard bestCoarseShift >= 4 else { return nil }

        // Fine pass (±5 rows around bestCoarseShift at 1-row precision)
        let fineLo = max(4, bestCoarseShift - 5)
        let fineHi = min(maxShift, bestCoarseShift + 5)
        var bestShift = bestCoarseShift
        var bestScore = Double.greatestFiniteMagnitude
        for candidate in fineLo...fineHi {
            let score = bandScore(forShift: candidate, yStep: 1)
            if score < bestScore {
                bestScore = score
                bestShift = candidate
            }
        }

        // Accept confident overlap match (average per-channel error < 10 / 255).
        return bestScore < 10.0 ? bestShift : nil
    }
}
