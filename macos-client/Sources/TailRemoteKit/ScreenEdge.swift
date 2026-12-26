import CoreGraphics
import Foundation

/// The side of this Mac's screens where the other computer stands.
public enum ScreenSide: String, CaseIterable, Sendable {
    case left, right, above, below

    public var opposite: ScreenSide {
        switch self {
        case .left: .right
        case .right: .left
        case .above: .below
        case .below: .above
        }
    }

    /// How much of a motion goes towards this side. Coordinates grow right and down.
    func component(_ dx: Double, _ dy: Double) -> Double {
        switch self {
        case .left: -dx
        case .right: dx
        case .above: -dy
        case .below: dy
        }
    }
}

/// This Mac's screens in global display coordinates (origin top left).
public struct EdgeLayout: Equatable, Sendable {
    public var screens: [CGRect]
    /// Corners belong to hot corners and window controls.
    public static let corner = 24.0

    public init(screens: [CGRect]) { self.screens = screens }

    /// How far along the outer edge the pointer is, 0...1, or nil when it is not touching that edge.
    public func fraction(at p: CGPoint, side: ScreenSide) -> Double? {
        guard let screen = screens.first(where: { $0.insetBy(dx: -1, dy: -1).contains(p) && Self.touches(p, $0, side) }) else { return nil }
        let beyond: CGPoint
        switch side {
        case .left: beyond = CGPoint(x: screen.minX - 2, y: p.y)
        case .right: beyond = CGPoint(x: screen.maxX + 2, y: p.y)
        case .above: beyond = CGPoint(x: p.x, y: screen.minY - 2)
        case .below: beyond = CGPoint(x: p.x, y: screen.maxY + 2)
        }
        guard !screens.contains(where: { $0.contains(beyond) }) else { return nil }
        let horizontal = side == .above || side == .below
        let offset = horizontal ? p.x - screen.minX : p.y - screen.minY
        let length = horizontal ? screen.width : screen.height
        guard offset >= Self.corner, offset <= length - Self.corner else { return nil }
        return offset / length
    }

    /// Where the pointer comes back, next to the edge it left through.
    public func point(at fraction: Double, side: ScreenSide, near p: CGPoint) -> CGPoint {
        guard let s = screens.first(where: { $0.insetBy(dx: -1, dy: -1).contains(p) }) ?? screens.first else { return p }
        let f = min(1, max(0, fraction)), inset = 3.0
        switch side {
        case .left: return CGPoint(x: s.minX + inset, y: s.minY + f * (s.height - 1))
        case .right: return CGPoint(x: s.maxX - inset, y: s.minY + f * (s.height - 1))
        case .above: return CGPoint(x: s.minX + f * (s.width - 1), y: s.minY + inset)
        case .below: return CGPoint(x: s.minX + f * (s.width - 1), y: s.maxY - inset)
        }
    }

    private static func touches(_ p: CGPoint, _ s: CGRect, _ side: ScreenSide) -> Bool {
        switch side {
        case .left: p.x <= s.minX + 1
        case .right: p.x >= s.maxX - 2
        case .above: p.y <= s.minY + 1
        case .below: p.y >= s.maxY - 2
        }
    }
}

/// Tells a deliberate push against an edge from merely touching it.
public struct EdgePush: Sendable {
    private let distance: Double
    private var pushed = 0.0
    private var last = -Double.infinity

    public init(distance: Double) { self.distance = distance }

    public mutating func reset() { pushed = 0 }

    /// Adds motion towards the edge while touching it; true once it was pushed far enough without a pause.
    public mutating func add(_ outward: Double, at time: TimeInterval) -> Bool {
        if time - last > 0.35 { pushed = 0 }
        last = time
        pushed = max(0, pushed + outward)
        guard pushed >= distance else { return false }
        pushed = 0
        return true
    }
}

/// The pointer on the other computer, driven only by motion.
public struct RemotePointer: Sendable {
    public let side: ScreenSide
    private let width: Double
    private let height: Double
    private var x: Double
    private var y: Double
    private var push = EdgePush(distance: 40)

    /// `fraction` is where along the shared edge the pointer crosses.
    public init(size: (width: Double, height: Double), side: ScreenSide, fraction: Double) {
        self.side = side
        width = max(2, size.width) - 1
        height = max(2, size.height) - 1
        switch side {
        case .left: (x, y) = (width, fraction * height)
        case .right: (x, y) = (0, fraction * height)
        case .above: (x, y) = (fraction * width, height)
        case .below: (x, y) = (fraction * width, 0)
        }
    }

    public var point: RemotePoint { RemotePoint(x: x / width, y: y / height) }
    public var fraction: Double { side == .left || side == .right ? y / height : x / width }

    /// Returns true when the pointer was pushed back over the shared edge.
    public mutating func move(dx: Double, dy: Double, at time: TimeInterval, canLeave: Bool) -> Bool {
        let wanted = (x: x + dx, y: y + dy)
        x = min(width, max(0, wanted.x))
        y = min(height, max(0, wanted.y))
        let back = side.opposite
        let past = back.component(wanted.x - x, wanted.y - y)
        guard canLeave, past > 0 else {
            if back.component(dx, dy) < 0 || !canLeave { push.reset() }
            return false
        }
        return push.add(past, at: time)
    }
}
