import AppKit

/// AppKit drops key-up events while Command is held, which would leave keys stuck on the host.
@objc(ViewerApplication)
final class ViewerApplication: NSApplication {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp, event.modifierFlags.contains(.command) {
            keyWindow?.sendEvent(event)
        } else {
            super.sendEvent(event)
        }
    }
}

MainActor.assumeIsolated {
    let app = ViewerApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
