import CoreGraphics
import Foundation

public struct WindowCandidate: Equatable, Hashable, Sendable {
    public let windowID: UInt32
    public let ownerPID: Int32
    public let ownerName: String
    public let title: String
    public let layer: Int
    public let cgBounds: CGGlobalRect

    public init(
        windowID: UInt32,
        ownerPID: Int32,
        ownerName: String,
        title: String,
        layer: Int,
        cgBounds: CGGlobalRect
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.title = title
        self.layer = layer
        self.cgBounds = cgBounds
    }
}

public struct WindowHitResult: Equatable, Sendable {
    public let window: WindowCandidate
    public let isOverlappedByHigherWindow: Bool

    public init(window: WindowCandidate, isOverlappedByHigherWindow: Bool) {
        self.window = window
        self.isOverlappedByHigherWindow = isOverlappedByHigherWindow
    }
}

public enum WindowHitTester {
    /// Hit-tests a front-to-back ordered list of on-screen windows at `cgPoint` and reports
    /// whether any higher window belonging to a different application overlaps the hit window.
    public static func hitTest(
        at cgPoint: CGGlobalPoint,
        in windowsFrontToBack: [WindowCandidate]
    ) -> WindowHitResult? {
        for (index, candidate) in windowsFrontToBack.enumerated() {
            if candidate.cgBounds.rect.contains(cgPoint.cgPoint) {
                let overlapped = windowsFrontToBack[..<index].contains { higher in
                    higher.ownerPID != candidate.ownerPID
                        && higher.cgBounds.rect.intersects(candidate.cgBounds.rect)
                }
                return WindowHitResult(window: candidate, isOverlappedByHigherWindow: overlapped)
            }
        }
        return nil
    }
}
