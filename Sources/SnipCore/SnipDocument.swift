import CoreGraphics
import Foundation

public enum CaptureMode: String, CaseIterable, Codable, Sendable {
    case rectangle
    case window
    case fullScreen
    case freeform
}

public struct DocumentSnapshot: Equatable, Sendable {
    public var annotations: [Annotation]
    public var cropRect: SnipPixelRect?

    public init(annotations: [Annotation] = [], cropRect: SnipPixelRect? = nil) {
        self.annotations = annotations
        self.cropRect = cropRect
    }
}

public struct SnipDocument: Sendable {
    public let id: UUID
    public let baseImage: CGImage
    public let scaleFactor: CGFloat
    public let captureMode: CaptureMode
    public let createdAt: Date
    public var annotations: [Annotation]
    public var cropRect: SnipPixelRect?

    public init(
        id: UUID = UUID(),
        baseImage: CGImage,
        scaleFactor: CGFloat,
        captureMode: CaptureMode,
        createdAt: Date = Date(),
        annotations: [Annotation] = [],
        cropRect: SnipPixelRect? = nil
    ) {
        self.id = id
        self.baseImage = baseImage
        self.scaleFactor = scaleFactor
        self.captureMode = captureMode
        self.createdAt = createdAt
        self.annotations = annotations
        self.cropRect = cropRect
    }

    public var snapshot: DocumentSnapshot {
        get { DocumentSnapshot(annotations: annotations, cropRect: cropRect) }
        set {
            annotations = newValue.annotations
            cropRect = newValue.cropRect
        }
    }

    public var pixelSize: CGSize {
        if let cropRect {
            return cropRect.rect.size
        }
        return CGSize(width: baseImage.width, height: baseImage.height)
    }

    /// Renders the flattened sRGB output (base image + annotations + redactions + crop).
    public func renderedImage() -> CGImage? {
        DocumentRenderer.render(self)
    }
}
