import AppKit
import TailRemoteKit

/// Turns local events into input for one host and remembers what is held down there.
/// Used by viewer windows and by screen edge control.
@MainActor
final class RemoteInput {
    weak var session: RemoteSession?
    /// Buttons go without a position, because the remote pointer is driven by motion alone.
    var isRelative = false
    private(set) var buttonsDown: Set<UInt8> = []
    /// Physical code -> code sent on the wire, so releases match even if the swap setting changes.
    private var keysDown: [String: String] = [:]
    private var lastPoint = RemotePoint(x: 0.5, y: 0.5)

    // MARK: Mouse

    func move(to p: RemotePoint, flags: NSEvent.ModifierFlags) {
        lastPoint = p
        session?.input?.move(to: p, modifiers: wireModifiers(flags), dragging: !buttonsDown.isEmpty)
    }

    func move(dx: Double, dy: Double, flags: NSEvent.ModifierFlags) {
        session?.input?.moveBy(dx: dx, dy: dy, modifiers: wireModifiers(flags))
    }

    func press(_ button: UInt8, at p: RemotePoint?, flags: NSEvent.ModifierFlags) {
        buttonsDown.insert(button)
        send(button, down: true, at: p, flags)
    }

    func release(_ button: UInt8, at p: RemotePoint?, flags: NSEvent.ModifierFlags) {
        guard buttonsDown.remove(button) != nil else { return }
        send(button, down: false, at: p, flags)
    }

    private func send(_ button: UInt8, down: Bool, at p: RemotePoint?, _ flags: NSEvent.ModifierFlags) {
        if isRelative {
            session?.input?.button(button, down: down, modifiers: wireModifiers(flags))
        } else {
            if let p { lastPoint = p }
            session?.input?.button(button, down: down, at: lastPoint, modifiers: wireModifiers(flags))
        }
    }

    func scroll(_ event: NSEvent, at p: RemotePoint?) {
        // Notched wheels report lines; 40 px per line matches what browsers send.
        let unit = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
        let dx = -event.scrollingDeltaX * unit, dy = -event.scrollingDeltaY * unit
        guard dx != 0 || dy != 0 else { return }
        session?.input?.wheel(dx: dx, dy: dy, at: isRelative ? nil : p, modifiers: wireModifiers(event.modifierFlags))
    }

    /// Button and wheel events, for callers that track the pointer themselves.
    func handleButtonOrWheel(_ event: NSEvent, at p: RemotePoint?) {
        let flags = event.modifierFlags
        switch event.type {
        case .leftMouseDown: press(0, at: p, flags: flags)
        case .leftMouseUp: release(0, at: p, flags: flags)
        case .rightMouseDown: press(2, at: p, flags: flags)
        case .rightMouseUp: release(2, at: p, flags: flags)
        case .otherMouseDown: if let b = Self.domButton(event) { press(b, at: p, flags: flags) }
        case .otherMouseUp: if let b = Self.domButton(event) { release(b, at: p, flags: flags) }
        case .scrollWheel: scroll(event, at: p)
        default: break
        }
    }

    static func domButton(_ event: NSEvent) -> UInt8? {
        switch event.buttonNumber {
        case 2: return 1
        case 3, 4: return UInt8(event.buttonNumber)
        default: return nil
        }
    }

    // MARK: Keyboard

    func handleKey(_ keyCode: UInt16, down: Bool, flags: NSEvent.ModifierFlags, isRepeat: Bool) {
        guard let code = KeyCodes.code(for: keyCode), let input = session?.input else { return }
        let modifiers = wireModifiers(flags)
        if down {
            if code == "KeyV", !isRepeat, isPaste(modifiers) { session?.syncClipboardForPaste() }
            keysDown[code] = code
        } else {
            // The matching press may have gone to the local menu.
            guard keysDown.removeValue(forKey: code) != nil else { return }
        }
        input.key(code, down: down, modifiers: modifiers, isRepeat: isRepeat)
    }

    func handleFlags(_ keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        // Device-dependent bits (IOLLEvent.h) tell left from right and press from release.
        let deviceBits: [String: UInt] = [
            "ControlLeft": 0x1, "ShiftLeft": 0x2, "ShiftRight": 0x4, "MetaLeft": 0x8, "MetaRight": 0x10,
            "AltLeft": 0x20, "AltRight": 0x40, "ControlRight": 0x2000,
        ]
        guard let code = KeyCodes.code(for: keyCode), let bit = deviceBits[code] else { return }
        let down = flags.rawValue & bit != 0
        guard down != (keysDown[code] != nil) else { return }
        let wire = down ? (swapsControlCommand ? KeyCodes.swappingControlAndCommand(code) : code) : keysDown[code]!
        keysDown[code] = down ? wire : nil
        session?.input?.key(wire, down: down, modifiers: wireModifiers(flags), isRepeat: false)
    }

    /// Releases everything held remotely, e.g. when the window loses focus mid-chord.
    func releaseAll() {
        for (code, wire) in keysDown.sorted(by: { a, _ in KeyCodes.modifier(for: a.key) == nil }) {
            keysDown[code] = nil
            session?.input?.key(wire, down: false, modifiers: [], isRepeat: false)
        }
        for button in buttonsDown { release(button, at: nil, flags: []) }
    }

    // MARK: Modifiers

    private var swapsControlCommand: Bool {
        Settings.swapControlCommand && ["windows", "linux"].contains(session?.host?.platform)
    }

    private func wireModifiers(_ flags: NSEvent.ModifierFlags) -> Modifiers {
        var m: Modifiers = []
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.option) { m.insert(.option) }
        if flags.contains(.command) { m.insert(.command) }
        if flags.contains(.capsLock) { m.insert(.capsLock) }
        return swapsControlCommand ? m.swappingControlAndCommand : m
    }

    private func isPaste(_ m: Modifiers) -> Bool {
        let chord = m.subtracting(.capsLock)
        return session?.host?.platform == "macos" ? chord == .command : chord == .control || chord == .command
    }
}
