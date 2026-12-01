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
    public var backdrop: BackdropPreset

    public init(
        annotations: [Annotation] = [],
        cropRect: SnipPixelRect? = nil,
        backdrop: BackdropPreset = .none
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
    public var backdrop: BackdropPreset

    public init(
        id: UUID = UUID(),
        baseImage: CGImage,
        scaleFactor: CGFloat,
        captureMode: CaptureMode,
        createdAt: Date = Date(),
        annotations: [Annotation] = [],
        cropRect: SnipPixelRect? = nil,
        backdrop: BackdropPreset = .none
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

    public var contentPixelSize: CGSize {
        if let cropRect {
            return cropRect.rect.size
        }
        return CGSize(width: baseImage.width, height: baseImage.height)
    }

    public var pixelSize: CGSize {
        let content = contentPixelSize
        if backdrop == .none {
            return content
        }
        let pad = DocumentRenderer.backdropPaddingPx(forContentSize: content, scaleFactor: scaleFactor)
        return CGSize(width: content.width + pad * 2, height: content.height + pad * 2)
    }

    /// Renders the flattened sRGB output (base image + pixelate + highlighters + spotlight + strokes/shapes/text/counters/magnifiers + solid redactions + crop + optional backdrop).
    public func renderedImage() -> CGImage? {
        DocumentRenderer.render(self)
    }
}
