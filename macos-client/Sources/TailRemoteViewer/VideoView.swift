import AppKit
import AVFoundation
import TailRemoteKit
import WebRTC

/// Hands decoded frames straight to the system compositor from WebRTC's thread.
final class FrameSink: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var size = CGSize.zero
    private var lastShown = ""
    var onSizeChange: ((CGSize) -> Void)?

    init() {
        renderer = layer.sampleBufferRenderer
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = .black
    }

    /// True when the displayed picture has changed since the previous call.
    func presentedSinceLastCheck() -> Bool? {
        guard #available(macOS 14.4, *) else { return nil }
        guard let shown = renderer.displayedPixelBuffer(), let surface = CVPixelBufferGetIOSurface(shown)?.takeUnretainedValue() else { return nil }
        // Decoders reuse surfaces, so compare the use count along with the identity.
        let id = "\(IOSurfaceGetID(surface))-\(IOSurfaceGetSeed(surface))"
        defer { lastShown = id }
        return id != lastShown
    }

    func reset() {
        lock.withLock {
            format = nil
            renderer.flush()
        }
    }

    func show(_ frame: RTCVideoFrame) {
        guard let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
        lock.lock()
        defer { lock.unlock() }
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: pixels) {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            Log.write("display layer flushed: \(renderer.error.map { "\($0)" } ?? "requires flush")")
            renderer.flush()
        }
        renderer.enqueue(sample)

        let newSize = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        if newSize != size {
            size = newSize
            DispatchQueue.main.async { [self] in onSizeChange?(newSize) }
        }
    }
}

/// Shows the remote picture and turns local mouse and keyboard events into remote input.
@MainActor
final class VideoView: NSView {
    let sink = FrameSink()
    let input = RemoteInput()
    var session: RemoteSession? {
        get { input.session }
        set { input.session = newValue }
    }
    private(set) var videoSize = CGSize.zero
    private var remoteCursor: NSCursor = .arrow
    private var cursorEmbedded = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = sink.layer
        wantsLayer = true
        sink.onSizeChange = { [weak self] in self?.videoSize = $0 }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .cursorUpdate, .inVisibleRect],
                                       owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    private var videoRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }

    private func remotePoint(_ event: NSEvent, clamped: Bool) -> RemotePoint? {
        let p = convert(event.locationInWindow, from: nil), r = videoRect
        guard r.width > 1, r.height > 1, clamped || r.contains(p) else { return nil }
        return RemotePoint(x: (p.x - r.minX) / (r.width - 1), y: (p.y - r.minY) / (r.height - 1))
    }

    // MARK: Cursor

    func apply(cursor message: HostMessage) {
        switch message {
        case .cursorEmbedded(let embedded): cursorEmbedded = embedded
        case .cursorShape(let shape): remoteCursor = Self.cursor(for: shape)
        default: return
        }
        guard let window, window.isKeyWindow else { return }
        if bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { updateCursor() }
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor() }
    private func updateCursor() { (cursorEmbedded ? Self.hidden : remoteCursor).set() }

    private static let hidden = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    private static func cursor(for shape: String) -> NSCursor {
        switch shape {
        case "none": return hidden
        case "text": return .iBeam
        case "pointer": return .pointingHand
        case "ew-resize": return .resizeLeftRight
        case "ns-resize": return .resizeUpDown
        case "crosshair": return .crosshair
        case "not-allowed": return .operationNotAllowed
        case "grab", "move": return .openHand
        case "grabbing": return .closedHand
        default: return .arrow
        }
    }

    // MARK: Game mouse

    /// While on, the local pointer is locked and only its motion is sent, as games expect from a real mouse.
    var isGameMouse: Bool { input.isRelative }
    private var pointerMonitor: Any?

    func setGameMouse(_ on: Bool, lockingPointer: Bool = true) {
        guard on != isGameMouse else { return }
        releaseAll()
        input.isRelative = on
        if on, lockingPointer, let window {
            // The frozen pointer has to be over this window for its events to arrive here.
            let center = window.convertPoint(toScreen: convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil))
            CGWarpMouseCursorPosition(CGPoint(x: center.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - center.y))
            CGAssociateMouseAndMouseCursorPosition(0)
            NSCursor.hide()
            window.acceptsMouseMovedEvents = true
            pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [
                .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .leftMouseUp,
                .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel,
            ]) { [weak self] event in
                MainActor.assumeIsolated { self?.handleGameMouse(event) }
                return nil
            }
        } else if !on, let monitor = pointerMonitor {
            NSEvent.removeMonitor(monitor)
            pointerMonitor = nil
            window?.acceptsMouseMovedEvents = false
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
    }

    func handleGameMouse(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            input.move(dx: event.deltaX, dy: event.deltaY, flags: event.modifierFlags)
        default:
            input.handleButtonOrWheel(event, at: nil)
        }
    }

    // MARK: Mouse

    private func move(_ event: NSEvent) {
        guard let p = remotePoint(event, clamped: !input.buttonsDown.isEmpty) else { return }
        input.move(to: p, flags: event.modifierFlags)
    }

    private func press(_ button: UInt8, _ event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let p = remotePoint(event, clamped: false) else { return }
        input.press(button, at: p, flags: event.modifierFlags)
    }

    private func release(_ button: UInt8, _ event: NSEvent) {
        input.release(button, at: remotePoint(event, clamped: true), flags: event.modifierFlags)
    }

    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func otherMouseDragged(with event: NSEvent) { move(event) }
    override func mouseDown(with event: NSEvent) { press(0, event) }
    override func mouseUp(with event: NSEvent) { release(0, event) }
    override func rightMouseDown(with event: NSEvent) { press(2, event) }
    override func rightMouseUp(with event: NSEvent) { release(2, event) }
    override func otherMouseDown(with event: NSEvent) { if let b = RemoteInput.domButton(event) { press(b, event) } }
    override func otherMouseUp(with event: NSEvent) { if let b = RemoteInput.domButton(event) { release(b, event) } }

    override func scrollWheel(with event: NSEvent) {
        guard let p = remotePoint(event, clamped: false) else { return }
        input.scroll(event, at: p)
    }

    override func magnify(with event: NSEvent) {
        guard let p = remotePoint(event, clamped: true) else { return }
        if event.phase == .began { session?.input?.magnify(.begin, amount: 0, at: p) }
        if event.magnification != 0 { session?.input?.magnify(.change, amount: event.magnification, at: p) }
        if event.phase == .ended || event.phase == .cancelled { session?.input?.magnify(.end, amount: 0, at: p) }
    }

    // MARK: Keyboard

    /// ⌃⌥⌘ chords stay local so there is always a way to reach this app's own menu.
    static func isLocalChord(_ flags: NSEvent.ModifierFlags) -> Bool { flags.isSuperset(of: [.control, .option, .command]) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown, event.modifierFlags.contains(.command),
              !Self.isLocalChord(event.modifierFlags), session?.state == .streaming else { return false }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        handleKey(event.keyCode, down: true, flags: event.modifierFlags, isRepeat: event.isARepeat)
    }
    override func keyUp(with event: NSEvent) {
        handleKey(event.keyCode, down: false, flags: event.modifierFlags, isRepeat: false)
    }
    override func flagsChanged(with event: NSEvent) { handleFlags(event.keyCode, flags: event.modifierFlags) }

    /// Also called by the system key tap.
    func handleKey(_ keyCode: UInt16, down: Bool, flags: NSEvent.ModifierFlags, isRepeat: Bool) {
        input.handleKey(keyCode, down: down, flags: flags, isRepeat: isRepeat)
    }
    func handleFlags(_ keyCode: UInt16, flags: NSEvent.ModifierFlags) { input.handleFlags(keyCode, flags: flags) }
    func releaseAll() { input.releaseAll() }
}
