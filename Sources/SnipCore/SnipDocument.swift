import CoreGraphics
import Foundation

public enum CaptureMode: String, CaseIterable, Codable, Sendable {
    case rectangle
    case window
    case fullScreen
    case freeform
    case scrolling
    case ocrQR
}

public struct DocumentSnapshot: Equatable, Sendable {
    public var annotations: [Annotation]
    public var cropRect: SnipPixelRect?
    public var backdrop: BackdropStyle

    public init(
        annotations: [Annotation] = [],
        cropRect: SnipPixelRect? = nil,
        backdrop: BackdropStyle = .none
    ) {
        self.annotations = annotations
        self.cropRect = cropRect
        self.backdrop = backdrop
    }
}

public struct SnipDocument: Sendable {
    public let id: UUID
    public var baseImage: CGImage
    public let scaleFactor: CGFloat
    public let captureMode: CaptureMode
    public let createdAt: Date
    public var annotations: [Annotation]
    public var cropRect: SnipPixelRect?
    public var backdrop: BackdropStyle

    public init(
        id: UUID = UUID(),
        baseImage: CGImage,
        scaleFactor: CGFloat,
        captureMode: CaptureMode,
        createdAt: Date = Date(),
        annotations: [Annotation] = [],
        cropRect: SnipPixelRect? = nil,
        backdrop: BackdropStyle = .none
    ) {
        self.id = id
        self.baseImage = baseImage
        self.scaleFactor = scaleFactor
        self.captureMode = captureMode
        self.createdAt = createdAt
        self.annotations = annotations
        self.cropRect = cropRect
        self.backdrop = backdrop
    }

    public var snapshot: DocumentSnapshot {
        get { DocumentSnapshot(annotations: annotations, cropRect: cropRect, backdrop: backdrop) }
        set {
            annotations = newValue.annotations
            cropRect = newValue.cropRect
            backdrop = newValue.backdrop
        }
    }

    public var nextCounterNumber: Int {
        let maxExisting = annotations.compactMap { ann -> Int? in
            if case .counter(_, _, let number, _, _) = ann { return number }
            return nil
        }.max() ?? 0
        return maxExisting + 1
    }

    public var baseRect: CGRect {
        CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height)
    }

    /// Visible canvas in base-image coordinates. It can reach past the capture when the crop was widened
    /// or an image layer was dragged over the edge; the extra area renders transparent.
    public var contentRect: CGRect {
        cropRect?.rect ?? baseRect
    }

    public var contentPixelSize: CGSize {
        contentRect.size
    }

    public var pixelSize: CGSize {
        let content = contentPixelSize
        if !backdrop.isVisible {
            return content
        }
        let pad = DocumentRenderer.backdropPaddingPx(forContentSize: content, scaleFactor: scaleFactor, style: backdrop)
        return CGSize(width: content.width + pad * 2, height: content.height + pad * 2)
    }

    /// Renders the flattened sRGB output (base image + pixelate + highlighters + spotlight + strokes/shapes/text/counters/magnifiers + solid redactions + crop + optional backdrop).
    public func renderedImage() -> CGImage? {
        DocumentRenderer.render(self)
    }
}
