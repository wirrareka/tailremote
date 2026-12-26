import AppKit
import Carbon.HIToolbox
import Combine
import CursorControl
import TailRemoteKit

/// Moves this Mac's mouse and keyboard to another computer when the pointer is pushed over a screen edge.
///
/// While local, a listen-only tap watches pointer motion and can never delay it. While remote, a second
/// tap swallows all input here and sends it to the host. Everything runs on the main run loop.
@MainActor
final class EdgeControl: ObservableObject {
    static let shared = EdgeControl()

    enum Status: Equatable {
        case off, needsPermission, ready, connecting, remote
        case problem(String)
    }

    @Published private(set) var status: Status = .off
    private(set) var session: RemoteSession?
    private(set) var isRemote = false
    var isLocked: Bool { input.isRelative }
    var hostName: String {
        guard let origin = Settings.edgeHost else { return "the other computer" }
        return session?.host?.name ?? Settings.recents.first { $0.origin == origin }?.name ?? HostAddress(origin)?.hostName ?? origin
    }

    private let input = RemoteInput()
    private let hud = EdgeHUD()
    private var layout = EdgeLayout(screens: [])
    private var push = EdgePush(distance: 80)
    private var pointer: RemotePointer?
    /// Where the pointer stays on this Mac meanwhile.
    private var anchor = CGPoint.zero
    private var pending: (fraction: Double, deadline: Date, fromEdge: Bool)?
    private var lastRemote = Date()
    private var watchTap: CFMachPort?
    private var controlTap: CFMachPort?
    private var hotKey: EventHotKeyRef?
    private var timer: Timer?
    private var heartbeat: Task<Void, Never>?
    private var watching: AnyCancellable?
    private var observers: [NSObjectProtocol] = []

    /// The host keeps its screen awake while connected, so an unused connection is dropped.
    private static let idleLimit: TimeInterval = 600
    private static let connectLimit: TimeInterval = 8
    /// Tests drive events by hand and must not touch the real pointer.
    var usesRealPointer = true { didSet { hud.isSilent = !usesRealPointer } }

    // MARK: Setup

    /// Applies the settings. Call after any of them changes and when the app becomes active.
    func update() {
        guard Settings.edgeEnabled, let origin = Settings.edgeHost else {
            stop()
            return
        }
        if session?.address.origin != origin || pointer?.side != nil && pointer?.side != Settings.edgeSide { drop() }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in MainActor.assumeIsolated { EdgeControl.shared.tick() } }
            observe()
        }
        readScreens()
        registerHotKey()
        guard AXIsProcessTrusted() else {
            status = .needsPermission
            return
        }
        if watchTap == nil {
            watchTap = makeTap([.mouseMoved], options: .listenOnly) { type, event in
                EdgeControl.shared.watch(type, event)
                return false
            }
        }
        if status == .off || status == .needsPermission { status = watchTap == nil ? .needsPermission : .ready }
    }

    private func stop() {
        drop()
        timer?.invalidate()
        timer = nil
        for tap in [watchTap, controlTap].compactMap({ $0 }) { CFMachPortInvalidate(tap) }
        (watchTap, controlTap) = (nil, nil)
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        status = .off
    }

    /// Returns control to this Mac and disconnects.
    func drop() {
        leave()
        pending = nil
        watching = nil
        session?.close()
        session = nil
        if status != .off, status != .needsPermission { status = .ready }
    }

    private func observe() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { EdgeControl.shared.readScreens() }
        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { EdgeControl.shared.drop() }
            })
        }
    }

    private func readScreens() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        layout = EdgeLayout(screens: ids.prefix(Int(count)).map(CGDisplayBounds))
    }

    private func tick() {
        if status == .needsPermission, AXIsProcessTrusted() { update() }
        if let watchTap, !CGEvent.tapIsEnabled(tap: watchTap) { CGEvent.tapEnable(tap: watchTap, enable: true) }
        if isRemote {
            lastRemote = Date()
        } else if session != nil, pending == nil, Date().timeIntervalSince(lastRemote) > Self.idleLimit {
            drop()
        }
    }

    private func makeTap(_ types: [CGEventType], options: CGEventTapOptions,
                         handler: @escaping @MainActor (CGEventType, CGEvent) -> Bool) -> CFMachPort? {
        // Gestures have no public CGEventType: 18-20 rotate and gesture phases, 29-31 gesture, magnify, swipe.
        let gestures: [UInt32] = options == .listenOnly ? [] : [18, 19, 20, 29, 30, 31]
        let mask = (types.map(\.rawValue) + gestures).reduce(CGEventMask(0)) { $0 | (1 << $1) }
        let context = Unmanaged.passRetained(TapHandler(handler)).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: options, eventsOfInterest: mask, callback: { _, type, event, context in
            let handler = Unmanaged<TapHandler>.fromOpaque(context!).takeUnretainedValue()
            return MainActor.assumeIsolated { handler.handle(type, event) } ? nil : Unmanaged.passUnretained(event)
        }, userInfo: context) else {
            Unmanaged<TapHandler>.fromOpaque(context).release()
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        return tap
    }

    private final class TapHandler {
        let handle: @MainActor (CGEventType, CGEvent) -> Bool
        init(_ handle: @escaping @MainActor (CGEventType, CGEvent) -> Bool) { self.handle = handle }
    }

    // MARK: Shortcut

    private static func arrow(for side: ScreenSide) -> Int {
        switch side {
        case .left: kVK_LeftArrow
        case .right: kVK_RightArrow
        case .above: kVK_UpArrow
        case .below: kVK_DownArrow
        }
    }

    /// ⌃⌥⌘ and the arrow pointing to the other computer works in every app, without any permission.
    private func registerHotKey() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        if !Self.installedHotKeyHandler {
            Self.installedHotKeyHandler = true
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                MainActor.assumeIsolated { EdgeControl.shared.enterFromMenu() }
                return noErr
            }, 1, &type, nil, nil)
        }
        RegisterEventHotKey(UInt32(Self.arrow(for: Settings.edgeSide)), UInt32(controlKey | optionKey | cmdKey),
                            EventHotKeyID(signature: 0x54524D54, id: 1), GetApplicationEventTarget(), 0, &hotKey)
    }
    private static var installedHotKeyHandler = false

    func enterFromMenu() {
        guard !isRemote, status != .off, status != .needsPermission else { return }
        request(fraction: 0.5)
    }

    // MARK: Crossing

    func watch(_ type: CGEventType, _ event: CGEvent) {
        guard type == .mouseMoved, !isRemote, pending == nil else { return }
        let side = Settings.edgeSide
        guard let fraction = layout.fraction(at: event.location, side: side) else {
            push.reset()
            return
        }
        let outward = side.outward(event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY))
        if push.add(outward, at: ProcessInfo.processInfo.systemUptime) { request(fraction: fraction, fromEdge: true) }
    }

    func crossForTesting(fraction: Double) { request(fraction: fraction) }

    private func request(fraction: Double, fromEdge: Bool = false) {
        if session?.state == .streaming {
            enter(fraction)
            return
        }
        guard pending == nil, let origin = Settings.edgeHost, let address = HostAddress(origin) else { return }
        session?.close()
        let session = RemoteSession(address: address, controlOnly: true)
        self.session = session
        let request = (fraction: fraction, deadline: Date().addingTimeInterval(Self.connectLimit), fromEdge: fromEdge)
        pending = request
        status = .connecting
        hud.show("Connecting to \(hostName)…", for: Self.connectLimit)
        // @Published fires before the value changes, hence the hop.
        watching = session.$state.dropFirst().receive(on: RunLoop.main).sink { [weak self] in self?.sessionChanged($0) }
        session.connect()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectLimit) { [weak self, weak session] in
            guard let self, let session, session === self.session, self.pending?.deadline == request.deadline else { return }
            self.fail("\(self.hostName) does not answer")
        }
    }

    private func sessionChanged(_ state: RemoteSession.State) {
        switch state {
        case .streaming:
            guard let pending else { status = .ready; return }
            self.pending = nil
            // Connecting may take a moment; do not grab a pointer that has gone back to work here.
            if pending.fromEdge, let p = CGEvent(source: nil)?.location, layout.fraction(at: p, side: Settings.edgeSide) == nil {
                status = .ready
                hud.show("\(hostName) is ready", for: 2)
                return
            }
            enter(pending.fraction)
        case .needsPasscode:
            fail("Open \(hostName) in the viewer once and enter its access code")
        case .reverseControl:
            fail("\(hostName) is currently controlling this Mac")
        case .failed(let reason):
            fail(reason)
        case .connecting, .recovering:
            guard isRemote else { return }
            leave()
            status = .ready
            hud.show("Lost \(hostName), back on this Mac", for: 3)
        }
    }

    private func fail(_ reason: String) {
        drop()
        status = .problem(reason)
        hud.show(reason, for: 4)
        Log.write("edge control: \(reason)")
    }

    private func enter(_ fraction: Double) {
        guard !isRemote, let session, let host = session.host, session.input != nil else { return }
        if usesRealPointer {
            if controlTap == nil {
                controlTap = makeTap([
                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .leftMouseUp,
                    .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel, .keyDown, .keyUp, .flagsChanged,
                ], options: .defaultTap) { EdgeControl.shared.handle($0, $1) }
            }
            guard let controlTap else {
                status = .needsPermission
                return
            }
            CGEvent.tapEnable(tap: controlTap, enable: true)
            guard CGEvent.tapIsEnabled(tap: controlTap) else { fail("macOS did not allow taking over the keyboard and mouse"); return }
            anchor = CGEvent(source: nil)?.location ?? .zero
            TRLockCursor()
        }
        isRemote = true
        lastRemote = Date()
        input.session = session
        input.isRelative = false
        let pointer = RemotePointer(size: host.controlSize, side: Settings.edgeSide, fraction: fraction)
        self.pointer = pointer
        status = .remote
        watchHost(session)
        session.syncClipboardOnEntry()
        input.move(to: pointer.point, flags: [])
        if IsSecureEventInputEnabled() {
            hud.show("A password field on this Mac is holding the keyboard. Only the mouse works on \(hostName)", for: 6)
        } else {
            hud.show("\(hostName)   \(Self.chord(Settings.edgeSide.opposite)) returns", for: 2)
        }
    }

    /// WebRTC takes about seven seconds to notice a dead host, too long to be without a pointer.
    private func watchHost(_ session: RemoteSession) {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                misses = await session.client.isAlive(timeout: 1) ? 0 : misses + 1
                guard !Task.isCancelled, let self, self.isRemote else { return }
                if misses == 2 {
                    self.fail("Lost \(self.hostName), back on this Mac")
                    return
                }
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    static func chord(_ side: ScreenSide) -> String {
        switch side {
        case .left: "⌃⌥⌘←"
        case .right: "⌃⌥⌘→"
        case .above: "⌃⌥⌘↑"
        case .below: "⌃⌥⌘↓"
        }
    }

    /// Gives the mouse and keyboard back to this Mac.
    func leave() {
        guard isRemote else { return }
        isRemote = false
        heartbeat?.cancel()
        lastRemote = Date()
        input.releaseAll()
        input.isRelative = false
        if usesRealPointer {
            if let controlTap { CGEvent.tapEnable(tap: controlTap, enable: false) }
            TRUnlockCursor(layout.point(at: pointer?.fraction ?? 0.5, side: Settings.edgeSide, near: anchor))
        }
        pointer = nil
        push.reset()
        if status == .remote { status = .ready }
    }

    // MARK: Remote input

    /// Returns true when the event must not reach this Mac.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Never leave the user without a pointer on either computer.
            if isRemote { leave() }
            return false
        }
        guard isRemote, var pointer else { return false }
        let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = event.getDoubleValueField(.mouseEventDeltaX), dy = event.getDoubleValueField(.mouseEventDeltaY)
            if input.isRelative {
                input.move(dx: dx, dy: dy, flags: flags)
                return true
            }
            let left = pointer.move(dx: dx, dy: dy, at: ProcessInfo.processInfo.systemUptime, canLeave: input.buttonsDown.isEmpty)
            self.pointer = pointer
            if left { leave() } else { input.move(to: pointer.point, flags: flags) }
        case .keyDown where VideoView.isLocalChord(flags) && keyCode == UInt16(Self.arrow(for: Settings.edgeSide.opposite)):
            leave()
        case .keyDown where VideoView.isLocalChord(flags) && keyCode == UInt16(kVK_ANSI_G):
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { toggleLock() }
        case .keyDown, .keyUp:
            input.handleKey(keyCode, down: type == .keyDown, flags: flags,
                            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .flagsChanged:
            input.handleFlags(keyCode, flags: flags)
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel:
            if let event = NSEvent(cgEvent: event) { input.handleButtonOrWheel(event, at: pointer.point) }
        default:
            break // Gestures would act on whatever is under the hidden pointer.
        }
        return true
    }

    /// Keeps the mouse on the other computer and sends pure motion, for games.
    private func toggleLock() {
        guard session?.host?.relativeMouse == true else {
            hud.show("Game mouse needs a newer TailRemote on \(hostName)", for: 4)
            return
        }
        input.releaseAll()
        input.isRelative.toggle()
        hud.show(input.isRelative ? "Game mouse on: the pointer stays on \(hostName). ⌃⌥⌘G turns it off" : "Game mouse off", for: 3)
    }
}

extension ScreenSide {
    fileprivate func outward(_ dx: Double, _ dy: Double) -> Double {
        switch self {
        case .left: -dx
        case .right: dx
        case .above: -dy
        case .below: dy
        }
    }
}

/// A short message near the bottom of the screen that never takes focus.
@MainActor
private final class EdgeHUD {
    private var panel: NSPanel?
    private var hide: DispatchWorkItem?

    var isSilent = false

    func show(_ text: String, for seconds: TimeInterval) {
        guard !isSilent else { return }
        hide?.cancel()
        panel?.orderOut(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 36, height: label.frame.height + 20)
        let back = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        back.material = .hudWindow
        back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = 10
        label.setFrameOrigin(NSPoint(x: 18, y: 10))
        back.addSubview(label)

        let panel = NSPanel(contentRect: back.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = back
        let mouse = NSEvent.mouseLocation
        let frame = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.minY + 80))
        panel.orderFrontRegardless()
        self.panel = panel
        let item = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hide = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }
}
