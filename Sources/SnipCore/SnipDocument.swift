import CoreGraphics
import Foundation

public enum CaptureMode: String, CaseIterable, Codable, Sendable {
    case rectangle
    case window
    case fullScreen
    case freeform
}

public struct SnipDocument: Sendable {
    public let id: UUID
    public let baseImage: CGImage
    public let scaleFactor: CGFloat
    public let captureMode: CaptureMode
    public let createdAt: Date
    public var cropRect: SnipPixelRect?

    public init(
        id: UUID = UUID(),
        baseImage: CGImage,
        scaleFactor: CGFloat,
        captureMode: CaptureMode,
        createdAt: Date = Date(),
        cropRect: SnipPixelRect? = nil
    ) {
        self.id = id
        self.baseImage = baseImage
        self.scaleFactor = scaleFactor
        self.captureMode = captureMode
        self.createdAt = createdAt
        self.cropRect = cropRect
    }

    public var pixelSize: CGSize {
        if let cropRect {
            return cropRect.rect.size
        }
        return CGSize(width: baseImage.width, height: baseImage.height)
    }
}
