import Foundation

/// Messages the host sends over the `input` DataChannel.
public enum HostMessage: Equatable, Sendable {
    case cursorEmbedded(Bool)
    case cursorShape(String)
    /// nil means the text was too large to push and must be fetched from /api/clipboard.
    case clipboardText(String?)
    case displayConfigurationChanged
    case sessionLocked
    case directionSwitched
    case sessionReplaced
    /// A valid frame this client does not act on yet (files, rich clipboard, updates...).
    case unhandled(UInt8)

    public init?(text: String) {
        switch text {
        case "display-configuration-changed": self = .displayConfigurationChanged
        case "session-locked": self = .sessionLocked
        case "direction-switched": self = .directionSwitched
        case "session-replaced": self = .sessionReplaced
        default: return nil
        }
    }

    public init?(binary data: Data) {
        let b = [UInt8](data)
        guard let op = b.first else { return nil }
        switch op {
        case 0x10:
            guard b.count >= 2 else { return nil }
            self = .cursorEmbedded(b[1] != 0)
        case 0x11:
            guard b.count >= 2, b.count >= 2 + Int(b[1]) else { return nil }
            self = .cursorShape(String(decoding: b[2..<(2 + Int(b[1]))], as: UTF8.self))
        case 0x12:
            guard b.count >= 6 else { return nil }
            if b[1] & 1 != 0 { self = .clipboardText(nil); return }
            let n = Int(b[2]) | Int(b[3]) << 8 | Int(b[4]) << 16 | Int(b[5]) << 24
            guard b.count - 6 >= n else { return nil }
            self = .clipboardText(String(decoding: b[6..<(6 + n)], as: UTF8.self))
        case 0x13...0x16:
            self = .unhandled(op)
        default:
            return nil
        }
    }
}
