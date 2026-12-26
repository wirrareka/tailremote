import Foundation

public struct Modifiers: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let shift = Modifiers(rawValue: 1)
    public static let control = Modifiers(rawValue: 2)
    public static let option = Modifiers(rawValue: 4)
    public static let command = Modifiers(rawValue: 8)
    public static let capsLock = Modifiers(rawValue: 16)

    /// Exchanges Control and Command, for driving Windows and Linux hosts from a Mac keyboard.
    public var swappingControlAndCommand: Modifiers {
        var out = subtracting([.control, .command])
        if contains(.control) { out.insert(.command) }
        if contains(.command) { out.insert(.control) }
        return out
    }
}

/// Position within the remote display, 0...1 on both axes with the origin at the top left.
public struct RemotePoint: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
        self.x = min(1, max(0, x.isFinite ? x : 0))
        self.y = min(1, max(0, y.isFinite ? y : 0))
    }
}

public enum MagnifyPhase: UInt8, Sendable { case begin = 0, change = 1, end = 2 }

/// Encodes viewer input into the binary DataChannel frames defined by web/input-sender.js.
public enum InputFrame {
    public static func move(_ p: RemotePoint, modifiers: Modifiers, sequence: UInt32) -> Data {
        var d = Data([0x01, modifiers.rawValue])
        d.append(point: p)
        d.append(le: sequence)
        return d
    }

    /// `button` uses DOM numbering: 0 left, 1 middle, 2 right, 3 back, 4 forward.
    public static func button(_ button: UInt8, down: Bool, at p: RemotePoint, modifiers: Modifiers, sequence: UInt32) -> Data {
        var d = Data([down ? 0x02 : 0x03, modifiers.rawValue, button])
        d.append(point: p)
        d.append(le: sequence)
        return d
    }

    /// Motion without a position, for games. Only for hosts that report `relativeMouse`.
    public static func relativeMove(dx: Int16, dy: Int16, modifiers: Modifiers) -> Data {
        var d = Data([0x09, modifiers.rawValue])
        d.append(le: dx)
        d.append(le: dy)
        return d
    }

    /// A button that leaves the remote pointer where it is. Only for hosts that report `relativeMouse`.
    public static func relativeButton(_ button: UInt8, down: Bool, modifiers: Modifiers) -> Data {
        Data([0x0A, modifiers.rawValue, button, down ? 1 : 0])
    }

    /// Deltas use DOM direction (positive scrolls down / right) in pixels. Without a point the pointer stays put.
    public static func wheel(dx: Float, dy: Float, at p: RemotePoint?, modifiers: Modifiers) -> Data {
        var d = Data([0x04, modifiers.rawValue, p == nil ? 0b01 : 0b11])
        d.append(point: p ?? RemotePoint(x: 0, y: 0))
        d.append(le: dx.bitPattern)
        d.append(le: dy.bitPattern)
        return d
    }

    public static func key(_ code: String, down: Bool, modifiers: Modifiers, isRepeat: Bool) -> Data? {
        let name = Data(code.utf8)
        guard (1...255).contains(name.count) else { return nil }
        return Data([down ? 0x05 : 0x06, modifiers.rawValue, isRepeat ? 1 : 0, UInt8(name.count)]) + name
    }

    public static func magnify(_ phase: MagnifyPhase, amount: Float, at p: RemotePoint) -> Data {
        var d = Data([0x08, phase.rawValue, 1])
        d.append(point: p)
        d.append(le: (amount.isFinite ? amount : 0).bitPattern)
        return d
    }
}

extension Data {
    mutating func append<T: FixedWidthInteger>(le value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func append(point p: RemotePoint) {
        append(le: UInt16((p.x * 65535).rounded()))
        append(le: UInt16((p.y * 65535).rounded()))
    }
}
