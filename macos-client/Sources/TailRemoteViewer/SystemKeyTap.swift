import AppKit

/// Captures shortcuts macOS normally keeps for itself (⌘Tab, ⌘Space, Mission Control...) while a
/// viewer window is focused. Needs Accessibility permission; without it other keys still work.
@MainActor
final class SystemKeyTap {
    static let shared = SystemKeyTap()
    /// The focused, streaming viewer, or nil when keys belong to this Mac.
    var target: VideoView? { didSet { if target !== oldValue { update() } } }

    private var tap: CFMachPort?

    static var isPermitted: Bool { AXIsProcessTrusted() }

    static func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    func update() {
        let wanted = target != nil && Settings.captureSystemKeys && Self.isPermitted
        if wanted, tap == nil { install() }
        if let tap { CGEvent.tapEnable(tap: tap, enable: wanted) }
    }

    private func install() {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        // Runs on the main run loop, so main actor state is safe to touch.
        let callback: CGEventTapCallBack = { _, type, event, _ in
            MainActor.assumeIsolated { SystemKeyTap.shared.handle(type, event) } ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback, userInfo: nil) else { return }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    /// Returns true when the event was sent to the remote host and must not reach this Mac.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            update()
            return false
        }
        guard let target, NSApp.isActive, !EdgeControl.shared.isRemote else { return false }
        let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .flagsChanged:
            target.handleFlags(keyCode, flags: flags)
        case .keyDown where VideoView.isLocalChord(flags):
            return false
        case .keyDown, .keyUp:
            target.handleKey(keyCode, down: type == .keyDown, flags: flags,
                             isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        default:
            return false
        }
        return true
    }
}
