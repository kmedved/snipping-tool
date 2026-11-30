import CoreGraphics
import Foundation

/// Explicit typed coordinate wrappers so CGGlobal, AppKitGlobal, DisplayPixel, and SnipPixel
/// values cannot be accidentally mixed.

public struct CGGlobalPoint: Equatable, Hashable, Sendable {
    public var x: CGFloat
    public var y: CGFloat
    public init(x: CGFloat, y: CGFloat) { self.x = x; self.y = y }
    public init(_ point: CGPoint) { self.x = point.x; self.y = point.y }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct CGGlobalRect: Equatable, Hashable, Sendable {
    public var rect: CGRect
    public init(_ rect: CGRect) { self.rect = rect }
    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct AppKitGlobalPoint: Equatable, Hashable, Sendable {
    public var x: CGFloat
    public var y: CGFloat
    public init(x: CGFloat, y: CGFloat) { self.x = x; self.y = y }
    public init(_ point: CGPoint) { self.x = point.x; self.y = point.y }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct AppKitGlobalRect: Equatable, Hashable, Sendable {
    public var rect: CGRect
    public init(_ rect: CGRect) { self.rect = rect }
    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct DisplayPixelPoint: Equatable, Hashable, Sendable {
    public var x: CGFloat
    public var y: CGFloat
    public init(x: CGFloat, y: CGFloat) { self.x = x; self.y = y }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct DisplayPixelRect: Equatable, Hashable, Sendable {
    public var rect: CGRect
    public init(_ rect: CGRect) { self.rect = rect }
    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct SnipPixelPoint: Equatable, Hashable, Sendable {
    public var x: CGFloat
    public var y: CGFloat
    public init(x: CGFloat, y: CGFloat) { self.x = x; self.y = y }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct SnipPixelRect: Equatable, Hashable, Sendable {
    public var rect: CGRect
    public init(_ rect: CGRect) { self.rect = rect }
    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Immutable snapshot of a single display's geometry captured at freeze time.
public struct DisplayGeometry: Equatable, Hashable, Sendable {
    public let displayID: UInt32
    /// Top-left primary-relative global coordinates (CoreGraphics / ScreenCaptureKit / CGWindowList).
    public let cgBounds: CGGlobalRect
    /// Bottom-left primary-relative global coordinates (NSScreen / NSWindow / NSEvent.mouseLocation).
    public let appKitFrame: AppKitGlobalRect
    public let scaleFactor: CGFloat
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let safeAreaTop: CGFloat

    public init(
        displayID: UInt32,
        cgBounds: CGGlobalRect,
        appKitFrame: AppKitGlobalRect,
        scaleFactor: CGFloat,
        safeAreaTop: CGFloat = 0
    ) {
        self.displayID = displayID
        self.cgBounds = cgBounds
        self.appKitFrame = appKitFrame
        self.scaleFactor = scaleFactor
        self.pixelWidth = Int((appKitFrame.rect.width * scaleFactor).rounded())
        self.pixelHeight = Int((appKitFrame.rect.height * scaleFactor).rounded())
        self.safeAreaTop = safeAreaTop
    }

    public var pixelBounds: DisplayPixelRect {
        DisplayPixelRect(x: 0, y: 0, width: CGFloat(pixelWidth), height: CGFloat(pixelHeight))
    }

    /// Converts a flipped (top-left origin, y-down) overlay-view rect in display-local points
    /// into clamped integral pixel coordinates within this display's captured image.
    public func displayPixelRect(fromLocalFlippedRect localRect: CGRect) -> DisplayPixelRect {
        let standardized = localRect.standardized
        let minX = max(0, min(CGFloat(pixelWidth), (standardized.minX * scaleFactor).rounded(.down)))
        let minY = max(0, min(CGFloat(pixelHeight), (standardized.minY * scaleFactor).rounded(.down)))
        let maxX = max(minX, min(CGFloat(pixelWidth), (standardized.maxX * scaleFactor).rounded(.up)))
        let maxY = max(minY, min(CGFloat(pixelHeight), (standardized.maxY * scaleFactor).rounded(.up)))
        return DisplayPixelRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Converts a CGGlobal rect into display-local flipped view points (clamped to this display).
    public func localFlippedRect(fromCGGlobal cgRect: CGGlobalRect) -> CGRect {
        let intersection = cgRect.rect.standardized.intersection(cgBounds.rect)
        guard !intersection.isNull, !intersection.isEmpty else { return .zero }
        return CGRect(
            x: intersection.minX - cgBounds.rect.minX,
            y: intersection.minY - cgBounds.rect.minY,
            width: intersection.width,
            height: intersection.height
        )
    }

    /// Converts a CGGlobal rect directly into clamped integral pixel coordinates on this display.
    public func displayPixelRect(fromCGGlobal cgRect: CGGlobalRect) -> DisplayPixelRect {
        displayPixelRect(fromLocalFlippedRect: localFlippedRect(fromCGGlobal: cgRect))
    }

    /// Converts a display-local flipped view rect back to CGGlobal coordinates.
    public func cgGlobalRect(fromLocalFlippedRect localRect: CGRect) -> CGGlobalRect {
        let s = localRect.standardized
        return CGGlobalRect(
            x: cgBounds.rect.minX + s.minX,
            y: cgBounds.rect.minY + s.minY,
            width: s.width,
            height: s.height
        )
    }
}

/// Converts between AppKitGlobal and CGGlobal coordinates using the primary display's height
/// (`NSScreen.screens[0].frame.height`, NEVER `NSScreen.main`).
public struct DisplaySpaceLayout: Equatable, Sendable {
    public let primaryDisplayHeight: CGFloat
    public let displays: [DisplayGeometry]

    public init(primaryDisplayHeight: CGFloat, displays: [DisplayGeometry]) {
        self.primaryDisplayHeight = primaryDisplayHeight
        self.displays = displays
    }

    public func cgGlobal(from point: AppKitGlobalPoint) -> CGGlobalPoint {
        CGGlobalPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    public func appKitGlobal(from point: CGGlobalPoint) -> AppKitGlobalPoint {
        AppKitGlobalPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    public func cgGlobal(from rect: AppKitGlobalRect) -> CGGlobalRect {
        let r = rect.rect.standardized
        return CGGlobalRect(
            x: r.minX,
            y: primaryDisplayHeight - r.maxY,
            width: r.width,
            height: r.height
        )
    }

    public func appKitGlobal(from rect: CGGlobalRect) -> AppKitGlobalRect {
        let r = rect.rect.standardized
        return AppKitGlobalRect(
            x: r.minX,
            y: primaryDisplayHeight - r.maxY,
            width: r.width,
            height: r.height
        )
    }

    public func display(forID displayID: UInt32) -> DisplayGeometry? {
        displays.first { $0.displayID == displayID }
    }

    public func displayContaining(cgPoint: CGGlobalPoint) -> DisplayGeometry? {
        displays.first { $0.cgBounds.rect.contains(cgPoint.cgPoint) }
    }

    public func displayContaining(appKitPoint: AppKitGlobalPoint) -> DisplayGeometry? {
        // Match using CGGlobal so half-open edge inclusion is consistent everywhere.
        if let match = displayContaining(cgPoint: cgGlobal(from: appKitPoint)) {
            return match
        }
        return displays.first { $0.appKitFrame.rect.contains(appKitPoint.cgPoint) }
    }

    public func displayPixelPoint(fromAppKitPoint point: AppKitGlobalPoint, on display: DisplayGeometry) -> DisplayPixelPoint {
        let cg = cgGlobal(from: point)
        return DisplayPixelPoint(
            x: (cg.x - display.cgBounds.rect.minX) * display.scaleFactor,
            y: (cg.y - display.cgBounds.rect.minY) * display.scaleFactor
        )
    }

    /// Helper for building a `DisplayGeometry` from AppKit `NSScreen` properties.
    public static func makeDisplayGeometry(
        displayID: UInt32,
        appKitFrame: CGRect,
        primaryDisplayHeight: CGFloat,
        scaleFactor: CGFloat,
        safeAreaTop: CGFloat = 0
    ) -> DisplayGeometry {
        let converter = DisplaySpaceLayout(primaryDisplayHeight: primaryDisplayHeight, displays: [])
        let cgBounds = converter.cgGlobal(from: AppKitGlobalRect(appKitFrame))
        return DisplayGeometry(
            displayID: displayID,
            cgBounds: cgBounds,
            appKitFrame: AppKitGlobalRect(appKitFrame),
            scaleFactor: scaleFactor,
            safeAreaTop: safeAreaTop
        )
    }
}
