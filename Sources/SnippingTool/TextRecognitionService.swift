import AppKit
import CoreGraphics
import Foundation
@preconcurrency import Vision
import VisionKit

enum TextRecognitionError: Error, LocalizedError {
    case analyzerUnavailable
    case noTextFound

    var errorDescription: String? {
        switch self {
        case .analyzerUnavailable:
            return "Live Text analysis is not supported on this Mac."
        case .noTextFound:
            return "No text or QR code was detected in this snip."
        }
    }
}

enum QuickRedactCategory: String, CaseIterable {
    case all = "All (Emails, Phones & URLs)"
    case emails = "Emails Only"
    case phones = "Phone Numbers Only"
    case urls = "URLs / Links Only"
}

/// Runs all OCR, QR barcode, and data-detection requests exclusively on flattened rendered images
/// (never raw un-redacted base images) so redacted text can never leak.
final class TextRecognitionService {
    private let analyzer = ImageAnalyzer()

    /// Extracts full text transcript via VisionKit `ImageAnalyzer` (optionally collapsing single line breaks).
    func extractTranscript(from flattenedImage: CGImage, removeLineBreaks: Bool = false) async throws -> String {
        guard ImageAnalyzer.isSupported else {
            throw TextRecognitionError.analyzerUnavailable
        }
        let config = ImageAnalyzer.Configuration([.text])
        let analysis = try await analyzer.analyze(flattenedImage, orientation: .up, configuration: config)
        var text = analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw TextRecognitionError.noTextFound
        }
        if removeLineBreaks {
            // Preserve paragraph breaks (double newlines), collapse single line wraps to spaces.
            text = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n\n")
                .map { $0.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "  ", with: " ") }
                .joined(separator: "\n\n")
        }
        return text
    }

    /// Detects QR codes first (`VNDetectBarcodesRequest`); falls back to OCR transcript.
    func extractTextOrQR(
        from flattenedImage: CGImage,
        removeLineBreaks: Bool = false
    ) async throws -> (text: String, isQR: Bool) {
        if let qr = await Self.detectFirstQRPayload(in: flattenedImage), !qr.isEmpty {
            return (qr, true)
        }
        let text = try await extractTranscript(from: flattenedImage, removeLineBreaks: removeLineBreaks)
        return (text, false)
    }

    /// Detects QR code payload if present in the flattened image.
    func detectQRCode(in flattenedImage: CGImage) async -> String? {
        await Self.detectFirstQRPayload(in: flattenedImage)
    }

    private nonisolated static func detectFirstQRPayload(in flattenedImage: CGImage) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr, .aztec, .dataMatrix]
                let handler = VNImageRequestHandler(cgImage: flattenedImage, orientation: .up, options: [:])
                do {
                    try handler.perform([request])
                    let payload = request.results?.compactMap { $0.payloadStringValue }.first
                    continuation.resume(returning: payload)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Produces a full `ImageAnalysis` for `ImageAnalysisOverlayView` (Interactive Live Text).
    func analyzeForLiveText(_ flattenedImage: CGImage) async throws -> ImageAnalysis {
        guard ImageAnalyzer.isSupported else {
            throw TextRecognitionError.analyzerUnavailable
        }
        let config = ImageAnalyzer.Configuration([.text, .machineReadableCode])
        return try await analyzer.analyze(flattenedImage, orientation: .up, configuration: config)
    }

    /// Detects bounding boxes of emails, phone numbers, and/or URLs in `flattenedImage`
    /// using Vision `VNRecognizeTextRequest` + `NSDataDetector`, returning rects in top-left
    /// `SnipPixel` coordinates (offset by `cropOrigin` so they map cleanly into `SnipDocument`).
    func detectQuickRedactRects(
        in flattenedImage: CGImage,
        category: QuickRedactCategory = .all,
        cropOrigin: CGPoint = .zero
    ) async throws -> [CGRect] {
        try await Self.runQuickRedactDetection(in: flattenedImage, category: category, cropOrigin: cropOrigin)
    }

    private nonisolated static func runQuickRedactDetection(
        in flattenedImage: CGImage,
        category: QuickRedactCategory,
        cropOrigin: CGPoint
    ) async throws -> [CGRect] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = false

                let handler = VNImageRequestHandler(cgImage: flattenedImage, orientation: .up, options: [:])
                do {
                    try handler.perform([request])
                    let observations = request.results ?? []
                    let detector = try NSDataDetector(
                        types: NSTextCheckingResult.CheckingType.link.rawValue
                            | NSTextCheckingResult.CheckingType.phoneNumber.rawValue
                    )
                    let emailRegex = try NSRegularExpression(
                        pattern: #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#,
                        options: [.caseInsensitive]
                    )

                    let imgW = CGFloat(flattenedImage.width)
                    let imgH = CGFloat(flattenedImage.height)
                    var rects: [CGRect] = []

                    for obs in observations {
                        guard let top = obs.topCandidates(1).first else { continue }
                        let str = top.string
                        let fullNSRange = NSRange(location: 0, length: (str as NSString).length)

                        var matchedRanges: [NSRange] = []
                        for match in detector.matches(in: str, options: [], range: fullNSRange) {
                            let isEmail = match.url?.scheme?.lowercased() == "mailto"
                            let isPhone = match.resultType == .phoneNumber
                            let isURL = match.resultType == .link && !isEmail
                            let keep: Bool
                            switch category {
                            case .all: keep = true
                            case .emails: keep = isEmail
                            case .phones: keep = isPhone
                            case .urls: keep = isURL
                            }
                            if keep {
                                matchedRanges.append(match.range)
                            }
                        }

                        if category == .all || category == .emails {
                            for match in emailRegex.matches(in: str, options: [], range: fullNSRange) {
                                if !matchedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                                    matchedRanges.append(match.range)
                                }
                            }
                        }

                        var lineRects: [CGRect] = []
                        for nsRange in matchedRanges {
                            guard let swiftRange = Range(nsRange, in: str),
                                  let box = try? top.boundingBox(for: swiftRange)?.boundingBox
                            else {
                                continue
                            }
                            // Vision boxes are normalized [0,1] with bottom-left origin -> flip to top-left SnipPixel.
                            let x = box.minX * imgW + cropOrigin.x
                            let y = (1.0 - box.maxY) * imgH + cropOrigin.y
                            let w = box.width * imgW
                            let h = box.height * imgH
                            // Generous proportional padding (~22% of line height) so ascenders/descenders
                            // and slight Vision substring box offsets never survive around redacted secrets.
                            let padX = max(6.0, h * 0.20)
                            let padY = max(5.0, h * 0.24)
                            let padded = CGRect(x: x, y: y, width: w, height: h).insetBy(dx: -padX, dy: -padY).integral
                            if padded.width >= 4, padded.height >= 4 {
                                lineRects.append(padded)
                            }
                        }

                        // Merge overlapping/touching boxes on the same line for clean continuous redaction bars.
                        for r in lineRects {
                            if let idx = rects.firstIndex(where: { $0.insetBy(dx: -2, dy: -2).intersects(r) }) {
                                rects[idx] = rects[idx].union(r)
                            } else {
                                rects.append(r)
                            }
                        }
                    }
                    continuation.resume(returning: rects)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
