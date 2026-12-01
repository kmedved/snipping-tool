import CoreGraphics
import Foundation

/// Pure vertical scroll stitcher for manual scrolling capture (requires zero Accessibility permissions).
/// Handles blank whitespace bands, sticky headers/footers, upward scroll rejection, ambiguous
/// periodic content rejection, fast-flick recovery, contiguous height/byte caps, and zero-copy assembly.
public final class ScrollStitcher {
    public private(set) var width: Int = 0
    public private(set) var totalHeight: Int = 0
    public private(set) var stitchedFrameCount: Int = 0

    /// Committed scrolling body RGBA8 sRGB rows (excluding any active sticky footer kept in `footerBytes`).
    private var accumulatedBodyBytes: [UInt8] = []
    /// Trailing sticky-footer rows from the latest anchored frame, appended only at final image assembly
    /// (or flushed back into `accumulatedBodyBytes` if a temporary stationary bottom disappears).
    private var footerBytes: [UInt8] = []
    private var footerRowCount: Int = 0

    /// Last frame that matched the stitched tail.
    private var anchoredFrameBytes: [UInt8] = []
    /// Most recent unmatched frame held so a user who flicks past a gap either scrolls back up
    /// (matching `anchoredFrameBytes` seamlessly) or continues smoothly (re-anchoring via `pendingFrameBytes`).
    private var pendingFrameBytes: [UInt8]?

    private var frameHeight: Int = 0
    private let maxTotalHeight: Int
    private let maxTotalBytes: Int

    public init(maxTotalHeight: Int = 24_000, maxTotalBytes: Int = ImageEncoder.maxSafeImageBytes) {
        self.maxTotalHeight = maxTotalHeight
        self.maxTotalBytes = maxTotalBytes
    }

    public enum AppendStatus: Equatable, Sendable {
        case initial
        case stitched
        case unchanged
        case scrolledUp
        case lostOverlap
        case reanchoredAfterGap
        case reachedLimit
        case invalidFrame
    }

    public struct AppendResult: Equatable, Sendable {
        public let appendedNewRows: Int
        public let totalHeight: Int
        public let status: AppendStatus

        public init(appendedNewRows: Int, totalHeight: Int, status: AppendStatus = .stitched) {
            self.appendedNewRows = appendedNewRows
            self.totalHeight = totalHeight
            self.status = status
        }
    }

    /// Compares `frame` against the anchored frame and appends newly scrolled rows.
    /// Returns the number of newly stitched rows and a status describing what occurred.
    @discardableResult
    public func appendFrame(_ frame: CGImage) -> AppendResult {
        guard let bytes = ImageEncoder.rgba8Bytes(for: frame) else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .invalidFrame)
        }
        let w = frame.width
        let h = frame.height
        guard w >= 16, h >= 32 else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .invalidFrame)
        }

        if stitchedFrameCount == 0 {
            let effectiveMaxH = effectiveMaxHeight(forWidth: w)
            let initialH = min(h, effectiveMaxH)
            guard initialH >= 32 else {
                return AppendResult(appendedNewRows: 0, totalHeight: 0, status: .invalidFrame)
            }
            width = w
            frameHeight = h
            totalHeight = initialH
            accumulatedBodyBytes = Array(bytes[0..<(initialH * w * 4)])
            footerBytes = []
            footerRowCount = 0
            anchoredFrameBytes = bytes
            pendingFrameBytes = nil
            stitchedFrameCount = 1
            return AppendResult(appendedNewRows: initialH, totalHeight: totalHeight, status: .initial)
        }

        guard w == width, h == frameHeight else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .invalidFrame)
        }

        let effectiveMaxH = effectiveMaxHeight(forWidth: w)
        if totalHeight >= effectiveMaxH {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .reachedLimit)
        }

        // Fast reject if frame is virtually identical to our anchored frame (user paused).
        if framesNearlyIdentical(anchoredFrameBytes, bytes, width: w, height: h) {
            pendingFrameBytes = nil
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .unchanged)
        }

        // 1. Primary match against the anchored tail frame.
        let primaryMatch = matchFrames(previous: anchoredFrameBytes, current: bytes, width: w, height: h)
        switch primaryMatch {
        case .matched(let dy, _, let stickyBottom):
            pendingFrameBytes = nil
            if dy == 0 {
                return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .unchanged)
            }
            if dy < 0 {
                return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .scrolledUp)
            }
            return commitMatchedDownwardShift(
                currentBytes: bytes,
                dy: dy,
                stickyBottom: stickyBottom,
                width: w,
                height: h,
                effectiveMaxH: effectiveMaxH,
                status: .stitched
            )

        case .noMatch:
            break
        }

        // 2. Fast-flick recovery: if we previously lost overlap, check if `bytes` is a clean steady
        //    downward scroll from the prior unmatched frame. If so, re-anchor cleanly instead of
        //    permanently stalling capture.
        if let pending = pendingFrameBytes,
           !framesNearlyIdentical(pending, bytes, width: w, height: h)
        {
            if case .matched(let dy, let stickyTop, let stickyBottom) = matchFrames(
                previous: pending,
                current: bytes,
                width: w,
                height: h
            ), dy >= 4 {
                return commitReanchorAfterGap(
                    pendingBytes: pending,
                    currentBytes: bytes,
                    dy: dy,
                    stickyTop: stickyTop,
                    stickyBottom: stickyBottom,
                    width: w,
                    height: h,
                    effectiveMaxH: effectiveMaxH
                )
            }
        }

        // Hold this unmatched frame so either scrolling back up recovers seamlessly or continuing
        // steady downward scrolling re-anchors on the next frame.
        pendingFrameBytes = bytes
        return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .lostOverlap)
    }

    public func makeStitchedImage() -> CGImage? {
        let rowStride = width * 4
        let bodyRows = rowStride > 0 ? accumulatedBodyBytes.count / rowStride : 0
        let outHeight = bodyRows + footerRowCount
        guard width > 0, outHeight > 0,
              accumulatedBodyBytes.count == bodyRows * rowStride,
              footerBytes.count == footerRowCount * rowStride
        else {
            return nil
        }

        var combined = Data(capacity: accumulatedBodyBytes.count + footerBytes.count)
        combined.append(contentsOf: accumulatedBodyBytes)
        if !footerBytes.isEmpty {
            combined.append(contentsOf: footerBytes)
        }
        guard let provider = CGDataProvider(data: combined as CFData) else { return nil }
        return CGImage(
            width: width,
            height: outHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowStride,
            space: ImageEncoder.sRGBColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    // MARK: - Commit Helpers

    private func effectiveMaxHeight(forWidth w: Int) -> Int {
        let rowBytes = max(4, w * 4)
        let byMemory = max(32, maxTotalBytes / rowBytes)
        return min(maxTotalHeight, min(ImageEncoder.maxSafeImageDimension, byMemory))
    }

    private func syncFooterHeight(to newFooterRows: Int, rowStride: Int) {
        if newFooterRows > footerRowCount {
            let delta = newFooterRows - footerRowCount
            let trimBytes = min(delta * rowStride, accumulatedBodyBytes.count)
            if trimBytes > 0 {
                accumulatedBodyBytes.removeLast(trimBytes)
            }
            footerRowCount = newFooterRows
        } else if newFooterRows < footerRowCount {
            let delta = footerRowCount - newFooterRows
            let flushBytes = min(delta * rowStride, footerBytes.count)
            if flushBytes > 0 {
                accumulatedBodyBytes.append(contentsOf: footerBytes[0..<flushBytes])
            }
            footerRowCount = newFooterRows
        }
    }

    private func commitMatchedDownwardShift(
        currentBytes: [UInt8],
        dy: Int,
        stickyBottom: Int,
        width w: Int,
        height h: Int,
        effectiveMaxH: Int,
        status: AppendStatus
    ) -> AppendResult {
        let rowStride = w * 4
        let contentBottom = h - stickyBottom
        let clampedDy = min(dy, contentBottom)
        guard clampedDy >= 1 else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .unchanged)
        }

        let remainingCapacity = max(0, effectiveMaxH - totalHeight)
        guard remainingCapacity > 0 else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .reachedLimit)
        }

        // Align body/footer boundary before appending new moving rows so sticky footers are never duplicated.
        syncFooterHeight(to: stickyBottom, rowStride: rowStride)

        let allowedNewRows = min(clampedDy, remainingCapacity)
        // Always take the NEXT contiguous rows starting at (contentBottom - clampedDy), NOT the bottom
        // of the frame, so hitting the height cap never introduces a gap.
        let srcStartRow = contentBottom - clampedDy
        let srcEndRow = srcStartRow + allowedNewRows
        accumulatedBodyBytes.append(contentsOf: currentBytes[(srcStartRow * rowStride)..<(srcEndRow * rowStride)])

        if stickyBottom > 0 {
            footerBytes = Array(currentBytes[(contentBottom * rowStride)..<(h * rowStride)])
        } else {
            footerBytes = []
        }

        totalHeight = (accumulatedBodyBytes.count / rowStride) + footerRowCount
        anchoredFrameBytes = currentBytes
        stitchedFrameCount += 1

        let finalStatus: AppendStatus = totalHeight >= effectiveMaxH ? .reachedLimit : status
        return AppendResult(appendedNewRows: allowedNewRows, totalHeight: totalHeight, status: finalStatus)
    }

    private func commitReanchorAfterGap(
        pendingBytes: [UInt8],
        currentBytes: [UInt8],
        dy: Int,
        stickyTop: Int,
        stickyBottom: Int,
        width w: Int,
        height h: Int,
        effectiveMaxH: Int
    ) -> AppendResult {
        let rowStride = w * 4
        let contentBottom = h - stickyBottom
        let remainingCapacity = max(0, effectiveMaxH - totalHeight)
        guard remainingCapacity > 0 else {
            return AppendResult(appendedNewRows: 0, totalHeight: totalHeight, status: .reachedLimit)
        }

        syncFooterHeight(to: stickyBottom, rowStride: rowStride)

        // Append the scrolling body of `pendingBytes` (skipping sticky header) + `dy` new rows from `currentBytes`.
        let pendingStartRow = min(stickyTop, contentBottom)
        let pendingBodyRows = max(0, contentBottom - pendingStartRow)
        let pendingAppendRows = min(pendingBodyRows, remainingCapacity)
        if pendingAppendRows > 0 {
            let startB = pendingStartRow * rowStride
            let endB = (pendingStartRow + pendingAppendRows) * rowStride
            accumulatedBodyBytes.append(contentsOf: pendingBytes[startB..<endB])
        }

        let afterPendingRemaining = max(0, remainingCapacity - pendingAppendRows)
        let currentStartRow = max(0, contentBottom - dy)
        let currentAppendRows = min(dy, afterPendingRemaining)
        if currentAppendRows > 0 {
            let startB = currentStartRow * rowStride
            let endB = (currentStartRow + currentAppendRows) * rowStride
            accumulatedBodyBytes.append(contentsOf: currentBytes[startB..<endB])
        }

        if stickyBottom > 0 {
            footerBytes = Array(currentBytes[(contentBottom * rowStride)..<(h * rowStride)])
        } else {
            footerBytes = []
        }

        let totalAdded = pendingAppendRows + currentAppendRows
        totalHeight = (accumulatedBodyBytes.count / rowStride) + footerRowCount
        anchoredFrameBytes = currentBytes
        pendingFrameBytes = nil
        stitchedFrameCount += 1

        let finalStatus: AppendStatus = totalHeight >= effectiveMaxH ? .reachedLimit : .reanchoredAfterGap
        return AppendResult(appendedNewRows: totalAdded, totalHeight: totalHeight, status: finalStatus)
    }

    // MARK: - Frame Fingerprinting & Robust Overlap Matching

    private enum MatchOutcome {
        case matched(dy: Int, stickyTop: Int, stickyBottom: Int)
        case noMatch
    }

    private struct RowFingerprint {
        let height: Int
        let cols: Int
        /// Compact `height * cols * 3` RGB samples evenly spaced across the inner horizontal span.
        let rgb: [UInt8]
        /// Per-row visual texture energy (horizontal + vertical gradient magnitude). Flat rows ~ 0.
        let energy: [Double]
    }

    private func buildFingerprint(_ bytes: [UInt8], width: Int, height: Int) -> RowFingerprint {
        let xStart = max(0, width / 12)
        let xEnd = max(xStart + 8, width - width / 12)
        let span = xEnd - xStart
        let cols = min(32, max(8, span))
        var rgb = [UInt8](repeating: 0, count: height * cols * 3)
        var energy = [Double](repeating: 0, count: height)

        for y in 0..<height {
            let srcRow = y * width * 4
            let dstRow = y * cols * 3
            var hGrad = 0
            var prevR = 0, prevG = 0, prevB = 0
            for c in 0..<cols {
                let x = xStart + (c * (span - 1)) / max(1, cols - 1)
                let si = srcRow + x * 4
                let r = Int(bytes[si])
                let g = Int(bytes[si + 1])
                let b = Int(bytes[si + 2])
                let di = dstRow + c * 3
                rgb[di] = UInt8(r)
                rgb[di + 1] = UInt8(g)
                rgb[di + 2] = UInt8(b)
                if c > 0 {
                    hGrad += abs(r - prevR) + abs(g - prevG) + abs(b - prevB)
                }
                prevR = r; prevG = g; prevB = b
            }
            var vGrad = 0
            if y > 0 {
                let prevRow = (y - 1) * cols * 3
                for i in 0..<(cols * 3) {
                    vGrad += abs(Int(rgb[dstRow + i]) - Int(rgb[prevRow + i]))
                }
            }
            let hMean = cols > 1 ? Double(hGrad) / Double((cols - 1) * 3) : 0
            let vMean = y > 0 ? Double(vGrad) / Double(cols * 3) : 0
            energy[y] = hMean + vMean
        }
        return RowFingerprint(height: height, cols: cols, rgb: rgb, energy: energy)
    }

    private func rowDifference(_ a: RowFingerprint, _ ay: Int, _ b: RowFingerprint, _ by: Int) -> Double {
        let stride = a.cols * 3
        let ai = ay * stride
        let bi = by * stride
        var diff = 0
        for k in 0..<stride {
            diff += abs(Int(a.rgb[ai + k]) - Int(b.rgb[bi + k]))
        }
        return Double(diff) / Double(stride)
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

    private func matchFrames(previous: [UInt8], current: [UInt8], width: Int, height: Int) -> MatchOutcome {
        let fpPrev = buildFingerprint(previous, width: width, height: height)
        let fpCurr = buildFingerprint(current, width: width, height: height)

        // Detect stationary sticky top / bottom regions (e.g. fixed nav bars / bottom toolbars).
        let maxStickyTop = height / 3
        let maxStickyBottom = height / 2

        var stickyTop = 0
        while stickyTop < maxStickyTop && rowDifference(fpPrev, stickyTop, fpCurr, stickyTop) < 1.2 {
            stickyTop += 1
        }
        if stickyTop < 4 { stickyTop = 0 }

        var stickyBottom = 0
        while stickyBottom < maxStickyBottom {
            let y = height - 1 - stickyBottom
            if y <= stickyTop + 48 { break }
            if rowDifference(fpPrev, y, fpCurr, y) < 1.2 {
                stickyBottom += 1
            } else {
                break
            }
        }
        if stickyBottom < 4 { stickyBottom = 0 }

        // Only treat top/bottom identical zones as sticky if the remaining moving window is large enough
        // AND actually contains visual texture.
        var activeTop = stickyTop
        var activeBottom = height - stickyBottom
        if activeBottom - activeTop < 48 {
            stickyTop = 0
            stickyBottom = 0
            activeTop = 0
            activeBottom = height
        } else {
            let movingTextured = (activeTop..<activeBottom).reduce(0) { acc, y in
                acc + ((fpPrev.energy[y] >= 2.5 || fpCurr.energy[y] >= 2.5) ? 1 : 0)
            }
            if movingTextured < 6 {
                stickyTop = 0
                stickyBottom = 0
                activeTop = 0
                activeBottom = height
            }
        }

        let activeH = activeBottom - activeTop
        let minOverlap = max(24, min(64, activeH / 5))
        let maxDownShift = activeH - minOverlap
        let maxUpShift = min(activeH / 2, maxDownShift)
        guard maxDownShift >= 4 else { return .noMatch }

        struct ShiftScore {
            let dy: Int
            let combinedError: Double
            let texturedError: Double
            let allError: Double
            let texturedRows: Int
            let meanEnergy: Double
        }

        func evaluate(dy: Int, rowStep: Int) -> ShiftScore? {
            let prevStart = activeTop + max(0, dy)
            let currStart = activeTop + max(0, -dy)
            let overlapH = activeH - abs(dy)
            guard overlapH >= minOverlap else { return nil }

            var allSum = 0.0
            var allCount = 0
            var texSum = 0.0
            var texCount = 0
            var energySum = 0.0

            var offset = 0
            while offset < overlapH {
                let py = prevStart + offset
                let cy = currStart + offset
                let diff = rowDifference(fpPrev, py, fpCurr, cy)
                allSum += diff
                allCount += 1

                let rowE = max(fpPrev.energy[py], fpCurr.energy[cy])
                if rowE >= 2.5 {
                    texSum += diff
                    texCount += 1
                    energySum += rowE
                }
                offset += rowStep
            }

            let minRequiredTex = max(3, min(10, (overlapH / rowStep) / 14))
            guard allCount > 0, texCount >= minRequiredTex else { return nil }

            let allErr = allSum / Double(allCount)
            let texErr = texSum / Double(texCount)
            let meanE = energySum / Double(texCount)
            // Blend full-overlap error with textured-row error so flat blank areas cannot hide
            // mismatched textured rows AND pure-blank overlaps never score as a free match.
            let combined = 0.65 * texErr + 0.35 * allErr
            return ShiftScore(
                dy: dy,
                combinedError: combined,
                texturedError: texErr,
                allError: allErr,
                texturedRows: texCount,
                meanEnergy: meanE
            )
        }

        // Coarse sweep across negative (upward), zero, and positive (downward) shifts.
        let coarseShiftStep = activeH > 500 ? 3 : 2
        let coarseRowStep = max(1, activeH / 96)

        var coarseScores: [ShiftScore] = []
        coarseScores.reserveCapacity((maxDownShift + maxUpShift) / coarseShiftStep + 4)

        var s = -maxUpShift
        while s <= maxDownShift {
            if let sc = evaluate(dy: s, rowStep: coarseRowStep) {
                coarseScores.append(sc)
            }
            s += coarseShiftStep
        }
        if let zeroScore = evaluate(dy: 0, rowStep: coarseRowStep) {
            coarseScores.append(zeroScore)
        }
        guard !coarseScores.isEmpty else { return .noMatch }

        // Keep the best distinct coarse peaks (separated by at least 6 rows) for 1-row fine refinement.
        coarseScores.sort { $0.combinedError < $1.combinedError }
        var candidateCenters: [Int] = [0]
        for entry in coarseScores {
            if candidateCenters.count >= 12 { break }
            if !candidateCenters.contains(where: { abs($0 - entry.dy) < 6 }) {
                candidateCenters.append(entry.dy)
            }
        }

        let fineRowStep = activeH > 800 ? 2 : 1
        var evaluatedByShift: [Int: ShiftScore] = [:]
        for center in candidateCenters {
            let lo = max(-maxUpShift, center - coarseShiftStep - 2)
            let hi = min(maxDownShift, center + coarseShiftStep + 2)
            for candidate in lo...hi where evaluatedByShift[candidate] == nil {
                if let sc = evaluate(dy: candidate, rowStep: fineRowStep) {
                    evaluatedByShift[candidate] = sc
                }
            }
        }

        guard let best = evaluatedByShift.values.min(by: {
            if abs($0.combinedError - $1.combinedError) < 1e-6 {
                return abs($0.dy) < abs($1.dy)
            }
            return $0.combinedError < $1.combinedError
        }) else {
            return .noMatch
        }

        // Compute the strongest non-adjacent runner-up shift (including coarse misses!) to detect
        // periodic / ambiguous patterns like sparse identical horizontal rules.
        let adjacentWindow = 8
        var runnerUpError = Double.greatestFiniteMagnitude
        for sc in evaluatedByShift.values where abs(sc.dy - best.dy) > adjacentWindow {
            if sc.combinedError < runnerUpError {
                runnerUpError = sc.combinedError
            }
        }
        for sc in coarseScores where abs(sc.dy - best.dy) > adjacentWindow {
            if sc.combinedError < runnerUpError {
                runnerUpError = sc.combinedError
            }
        }

        // Confidence gate:
        // 1. Absolute + energy-relative accuracy threshold on textured rows & full overlap.
        let energyBound = max(2.5, min(9.5, best.meanEnergy * 0.25))
        guard best.combinedError < energyBound,
              best.texturedError < min(10.0, energyBound * 1.2),
              best.allError < 9.0
        else {
            return .noMatch
        }

        // 2. Ambiguity / periodicity gate: reject if another distant shift also matches closely.
        if runnerUpError < Double.greatestFiniteMagnitude {
            if best.combinedError < 1.5 {
                // Even an exact match is rejected if a distant shift ALSO looks identical (periodic rules).
                if runnerUpError < 2.5 {
                    return .noMatch
                }
            } else {
                if runnerUpError < best.combinedError * 1.45 + 3.0 {
                    return .noMatch
                }
            }
        }

        // 3. Reject tiny spurious downward shifts (1..3px jitter) unless dy <= 0 (unchanged / scrolled up).
        if best.dy > 0 && best.dy < 4 {
            return .matched(dy: 0, stickyTop: stickyTop, stickyBottom: stickyBottom)
        }

        return .matched(dy: best.dy, stickyTop: stickyTop, stickyBottom: stickyBottom)
    }
}
