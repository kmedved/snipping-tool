import CoreGraphics
import Foundation

public enum CropAspect: String, CaseIterable, Sendable {
    case free
    case original
    case square
    case fourThree
    case threeTwo
    case sixteenNine
    case nineSixteen

    public var title: String {
        switch self {
        case .free: return "Free"
        case .original: return "Original"
        case .square: return "1:1"
        case .fourThree: return "4:3"
        case .threeTwo: return "3:2"
        case .sixteenNine: return "16:9"
        case .nineSixteen: return "9:16"
        }
    }

    /// Width divided by height, or `nil` for a free crop.
    public func ratio(original: CGSize) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original: return original.height > 0 ? original.width / original.height : nil
        case .square: return 1
        case .fourThree: return 4.0 / 3.0
        case .threeTwo: return 3.0 / 2.0
        case .sixteenNine: return 16.0 / 9.0
        case .nineSixteen: return 9.0 / 16.0
        }
    }
}

/// The eight grab points of a rectangle, shared by the editor crop and the overlay's adjust step.
public enum RectHandle: CaseIterable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var x: CGFloat {
        switch self {
        case .topLeft, .left, .bottomLeft: return -1
        case .top, .bottom: return 0
        case .topRight, .right, .bottomRight: return 1
        }
    }

    var y: CGFloat {
        switch self {
        case .topLeft, .top, .topRight: return -1
        case .left, .right: return 0
        case .bottomLeft, .bottom, .bottomRight: return 1
        }
    }

    public func point(in r: CGRect) -> CGPoint {
        CGPoint(x: r.midX + x * r.width * 0.5, y: r.midY + y * r.height * 0.5)
    }

    /// Nearest handle within `radius` of `p`, corners first.
    public static func hit(at p: CGPoint, in r: CGRect, radius: CGFloat) -> RectHandle? {
        let corners: [RectHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]
        let edges: [RectHandle] = [.top, .bottom, .left, .right]
        return (corners + edges).first { hypot($0.point(in: r).x - p.x, $0.point(in: r).y - p.y) <= radius }
    }
}

public enum CropGeometry {
    /// Largest centered rect of `aspect` that fits inside `rect`.
    public static func fitted(_ rect: CGRect, aspect: CGFloat?) -> CGRect {
        guard let aspect, rect.width > 0, rect.height > 0 else { return rect }
        let w = min(rect.width, rect.height * aspect)
        let h = w / aspect
        return CGRect(x: rect.midX - w * 0.5, y: rect.midY - h * 0.5, width: w, height: h)
    }

    /// Moves `handle` of `rect` to `point`, holding `aspect` when given and never leaving `bounds`.
    public static func resized(_ rect: CGRect, handle: RectHandle, to point: CGPoint, aspect: CGFloat?, within bounds: CGRect) -> CGRect {
        let p = CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX), y: min(max(point.y, bounds.minY), bounds.maxY))
        guard let aspect else {
            var x0 = rect.minX, x1 = rect.maxX, y0 = rect.minY, y1 = rect.maxY
            if handle.x < 0 { x0 = p.x } else if handle.x > 0 { x1 = p.x }
            if handle.y < 0 { y0 = p.y } else if handle.y > 0 { y1 = p.y }
            return CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
        }

        // Anchor on the opposite corner or edge midpoint and grow away from it.
        let anchor = CGPoint(x: rect.midX - handle.x * rect.width * 0.5, y: rect.midY - handle.y * rect.height * 0.5)
        let reachX = max(0, (p.x - anchor.x) * handle.x)
        let reachY = max(0, (p.y - anchor.y) * handle.y)
        var w: CGFloat
        if handle.x == 0 { w = reachY * aspect } else if handle.y == 0 { w = reachX } else { w = max(reachX, reachY * aspect) }

        func room(_ direction: CGFloat, _ at: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            if direction > 0 { return high - at }
            if direction < 0 { return at - low }
            return 2 * min(at - low, high - at)
        }
        w = min(w, room(handle.x, anchor.x, bounds.minX, bounds.maxX), room(handle.y, anchor.y, bounds.minY, bounds.maxY) * aspect)
        let h = w / aspect
        return CGRect(x: anchor.x + (handle.x - 1) * 0.5 * w, y: anchor.y + (handle.y - 1) * 0.5 * h, width: w, height: h)
    }

    /// Rect dragged out from `start`, holding `aspect` when given.
    public static func drawn(from start: CGPoint, to point: CGPoint, aspect: CGFloat?, within bounds: CGRect) -> CGRect {
        let handle: RectHandle = point.x >= start.x
            ? (point.y >= start.y ? .bottomRight : .topRight)
            : (point.y >= start.y ? .bottomLeft : .topLeft)
        let s = CGPoint(x: min(max(start.x, bounds.minX), bounds.maxX), y: min(max(start.y, bounds.minY), bounds.maxY))
        return resized(CGRect(origin: s, size: .zero), handle: handle, to: point, aspect: aspect, within: bounds)
    }
}
