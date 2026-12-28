import CoreGraphics
import CryptoKit
import Foundation

/// The editable form of an auto-saved snip, stored beside (never inside) the flattened PNG so arrows and
/// text can be changed after reopening it from the Library.
///
/// Anything hidden stays hidden: a snip with a redaction, pixelation, blur or filled shape has no editable
/// form at all, and what a crop cut away (capture pixels, parts of pasted pictures, text, pen ink) is dropped.
public struct EditableSnip: Codable, Sendable {
    /// Hash of the flattened PNG this belongs to; a file changed by anything else no longer matches.
    public let flattenedSHA256: String
    let scaleFactor: Double
    let captureMode: CaptureMode
    let createdAt: Date
    let basePNG: Data
    let annotations: [Annotation]
    let backdrop: BackdropStyle

    public init?(document: SnipDocument, flattenedPNG: Data) {
        guard !document.annotations.isEmpty || document.backdrop.isVisible,
              !document.annotations.contains(where: \.hidesContent)
        else { return nil }

        let canvas = document.contentRect.integral
        guard let (kept, flattenedText) = Self.withoutCroppedContent(document, canvas: canvas) else { return nil }
        var bare = document
        bare.annotations = flattenedText
        bare.backdrop = .none
        guard let base = DocumentRenderer.render(bare), let png = ImageEncoder.encodePNG(base) else { return nil }

        flattenedSHA256 = Self.sha256(flattenedPNG)
        scaleFactor = Double(document.scaleFactor)
        captureMode = document.captureMode
        createdAt = document.createdAt
        basePNG = png
        annotations = kept.map { $0.translated(by: CGPoint(x: -canvas.minX, y: -canvas.minY)) }
        backdrop = document.backdrop
    }

    /// Splits annotations into those that can stay editable without revealing anything a crop cut away, and text
    /// labels that can't and are drawn into the picture instead. `nil` if doing that would change how the snip looks.
    private static func withoutCroppedContent(
        _ document: SnipDocument,
        canvas: CGRect
    ) -> (kept: [Annotation], flattenedText: [Annotation])? {
        let visible = document.annotations.filter { $0.bounds(scaleFactor: document.scaleFactor).intersects(canvas) }
        // Without a crop, something reaching over the edge was put there, not cut away.
        guard document.cropRect != nil else { return (visible, []) }

        var kept: [Annotation] = []
        var flattenedText: [Annotation] = []
        for annotation in visible {
            switch annotation {
            case .image(let id, let rect, let layer) where !canvas.contains(rect.standardized):
                let part = rect.standardized.intersection(canvas).integral
                guard part.width >= 1, part.height >= 1 else { continue }
                guard let clipped = DocumentRenderer.renderVisiblePart(of: layer.cgImage, in: rect.standardized, visible: part) else { return nil }
                kept.append(.image(id: id, rect: part, image: LayerImage(cgImage: clipped)))

            case .text(_, let origin, let text, _, let fontSizePx, _)
                where !canvas.contains(CGRect(origin: origin, size: TextLayoutHelper.measure(text: text, fontSizePx: fontSizePx))):
                flattenedText.append(annotation)

            case .pen(let id, let points, let color, let width):
                for (index, run) in runs(of: points, reaching: canvas.insetBy(dx: -width, dy: -width)).enumerated() {
                    kept.append(.pen(id: index == 0 ? id : UUID(), points: run, color: color, lineWidthPx: width))
                }

            default:
                kept.append(annotation)
            }
        }

        // Flattened text ends up underneath everything else, which only looks the same if nothing touches it.
        for text in flattenedText {
            let box = text.bounds(scaleFactor: document.scaleFactor)
            for other in kept {
                switch other {
                case .magnifier: continue
                case .spotlight: return nil
                default: if other.bounds(scaleFactor: document.scaleFactor).intersects(box) { return nil }
                }
            }
        }
        return (kept, flattenedText)
    }

    /// The stretches of a pen stroke that can be seen in `area`, plus the few points that shape the curve into it.
    private static func runs(of points: [CGPoint], reaching area: CGRect) -> [[CGPoint]] {
        guard points.count > 2 else { return [points] }
        var keep = [Bool](repeating: false, count: points.count)
        for i in 1..<(points.count - 1) {
            // The curve around point i never leaves the box of the points on either side of it.
            let xs = points[(i - 1)...(i + 1)].map(\.x), ys = points[(i - 1)...(i + 1)].map(\.y)
            let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            guard box.insetBy(dx: -0.5, dy: -0.5).intersects(area) else { continue }
            for j in max(0, i - 2)...min(points.count - 1, i + 2) { keep[j] = true }
        }
        return points.indices.split { !keep[$0] }.map { $0.map { points[$0] } }
    }

    public func makeDocument() -> SnipDocument? {
        guard let raw = ImageEncoder.decodeImage(basePNG), let base = ImageEncoder.convertToSRGB(raw) else { return nil }
        return SnipDocument(
            baseImage: base,
            scaleFactor: CGFloat(scaleFactor),
            captureMode: captureMode,
            createdAt: createdAt,
            annotations: annotations,
            backdrop: backdrop
        )
    }

    public func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> EditableSnip {
        try PropertyListDecoder().decode(EditableSnip.self, from: data)
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
