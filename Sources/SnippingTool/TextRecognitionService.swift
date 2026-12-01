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
            return "No text was detected in this snip."
        }
    }
}

/// Runs all OCR and data-detection requests exclusively on flattened rendered images
/// (never raw un-redacted base images) so redacted text can never leak.
final class TextRecognitionService {
    private let analyzer = ImageAnalyzer()

    /// Extracts full text transcript via VisionKit `ImageAnalyzer` (Phase 2 Copy All Text).
    func extractTranscript(from flattenedImage: CGImage) async throws -> String {
        guard ImageAnalyzer.isSupported else {
            throw TextRecognitionError.analyzerUnavailable
        }
        let config = ImageAnalyzer.Configuration([.text])
        let analysis = try await analyzer.analyze(flattenedImage, orientation: .up, configuration: config)
        let text = analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw TextRecognitionError.noTextFound
        }
        return text
    }

    /// Produces a full `ImageAnalysis` for `ImageAnalysisOverlayView` (Phase 3 Interactive Live Text).
    func analyzeForLiveText(_ flattenedImage: CGImage) async throws -> ImageAnalysis {
        guard ImageAnalyzer.isSupported else {
            throw TextRecognitionError.analyzerUnavailable
        }
        let config = ImageAnalyzer.Configuration([.text, .machineReadableCode])
        return try await analyzer.analyze(flattenedImage, orientation: .up, configuration: config)
    }

    /// Detects bounding boxes of emails, phone numbers, and URLs in `flattenedImage`
    /// using Vision `VNRecognizeTextRequest` + `NSDataDetector`, returning rects in top-left
    /// `SnipPixel` coordinates (offset by `cropOrigin` so they map cleanly into `SnipDocument`).
    func detectQuickRedactRects(
        in flattenedImage: CGImage,
        cropOrigin: CGPoint = .zero
    ) async throws -> [CGRect] {
        try await Self.runQuickRedactDetection(in: flattenedImage, cropOrigin: cropOrigin)
    }

    private nonisolated static func runQuickRedactDetection(
        in flattenedImage: CGImage,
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
                    // Additional lightweight email regex fallback (covers plain emails NSDataDetector may treat as mailto links).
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
                            matchedRanges.append(match.range)
                        }
                        for match in emailRegex.matches(in: str, options: [], range: fullNSRange) {
                            if !matchedRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                                matchedRanges.append(match.range)
                            }
                        }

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
                            let padded = CGRect(x: x, y: y, width: w, height: h).insetBy(dx: -4, dy: -3)
                            if padded.width >= 4, padded.height >= 4 {
                                rects.append(padded)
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
