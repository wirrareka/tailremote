import AppKit
import Combine
import SwiftUI
import TailRemoteKit

/// A window showing one remote desktop.
@MainActor
final class ViewerWindowController: NSWindowController, NSWindowDelegate {
    let session: RemoteSession
    let video = VideoView(frame: .zero)
    var onClose: (() -> Void)?

    private let overlay: NSHostingView<ConnectionOverlay>
    private let badge = Badge()
    private var watching: Set<AnyCancellable> = []
    private var statsTimer: Timer?
    private var lastBytes = 0
    private(set) var showsStatistics = false
    private var badgeTimer: Timer?

    init(address: HostAddress) {
        session = RemoteSession(address: address)
        overlay = NSHostingView(rootView: ConnectionOverlay(session: session))
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let width = min(1440, screen.width * 0.85)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: min(width * 0.625, screen.height * 0.85)),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = address.hostName
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()

        let content = NSView()
        window.contentView = content
        for view in [video, overlay] as [NSView] {
            view.frame = content.bounds
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
        }
        badge.isHidden = true
        content.addSubview(badge)

        video.session = session
        let sink = video.sink
        session.onFrame = { sink.show($0) }
        session.onResetDisplay = { sink.reset() }
        session.isPresenting = { [weak window] in
            // Hidden and covered windows are not redrawn, which is no fault.
            window?.occlusionState.contains(.visible) == true ? sink.presentedSinceLastCheck() : nil
        }
        session.onCursor = { [weak self] in self?.video.apply(cursor: $0) }
        session.onHostChanged = { [weak self] in
            guard let self else { return }
            self.window?.title = self.session.host?.name ?? address.hostName
        }
        session.$state.receive(on: RunLoop.main).sink { [weak self] in self?.stateChanged($0) }.store(in: &watching)
        session.connect()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func stateChanged(_ state: RemoteSession.State) {
        let streaming = state == .streaming
        overlay.isHidden = streaming || state == .recovering
        if streaming { window?.makeFirstResponder(video) }
        if !streaming, state != .recovering { video.setGameMouse(false) }
        updateKeyTarget()
    }

    private func updateKeyTarget() {
        let active = window?.isKeyWindow == true && session.state == .streaming
        if active {
            SystemKeyTap.shared.target = video
        } else if SystemKeyTap.shared.target === video {
            SystemKeyTap.shared.target = nil
        }
    }

    // MARK: Window delegate

    func windowDidBecomeKey(_ notification: Notification) { updateKeyTarget() }

    func windowDidResignKey(_ notification: Notification) {
        video.setGameMouse(false)
        video.releaseAll()
        updateKeyTarget()
    }

    func windowWillClose(_ notification: Notification) {
        video.setGameMouse(false)
        video.releaseAll()
        if SystemKeyTap.shared.target === video { SystemKeyTap.shared.target = nil }
        statsTimer?.invalidate()
        session.close()
        onClose?()
    }

    /// Hides the menu bar entirely: revealing it on hover would cover the remote one.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        [.fullScreen, .hideMenuBar, .hideDock]
    }

    func windowDidEnterFullScreen(_ notification: Notification) { show("⌃⌥⌘F leaves full screen", for: 3) }

    func toggleGameMouse() {
        if video.isGameMouse {
            video.setGameMouse(false)
            show("Game mouse off", for: 2)
        } else if session.state != .streaming {
            return
        } else if session.host?.relativeMouse == true {
            video.setGameMouse(true)
            show("Game mouse on. ⌃⌥⌘G releases the pointer", for: 4)
        } else {
            show("Game mouse needs a newer TailRemote on the other computer", for: 5)
        }
    }

    // MARK: Badge

    private func show(_ text: String, for seconds: TimeInterval? = nil) {
        badge.text = text
        badge.setFrameOrigin(NSPoint(x: 12, y: (badge.superview?.bounds.height ?? 0) - badge.frame.height - 12))
        badge.isHidden = false
        badgeTimer?.invalidate()
        guard let seconds else { return }
        badgeTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.badge.isHidden = true }
        }
    }

    func toggleStatistics(log: Bool = false) {
        showsStatistics.toggle()
        statsTimer?.invalidate()
        badge.isHidden = true
        guard showsStatistics else { return }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let s = await self.session.statistics(), self.showsStatistics else { return }
                let mbps = Double(max(0, s.bytes - self.lastBytes)) * 8 / 1e6
                self.lastBytes = s.bytes
                let line = String(format: "%@ %dx%d  %.0f fps  %.1f Mbps  RTT %.1f ms  decode %.1f ms  buffer %.1f ms  lost %d  dropped %d",
                                  s.codec, s.width, s.height, s.fps, mbps, s.rttMs, s.decodeMs, s.jitterBufferMs, s.packetsLost, s.dropped)
                self.show(line)
                if log { print("stats", line, "received", s.received, "decoded", s.decoded, "keyframes", s.keyframes, "pli", s.keyframeRequests, "nack", s.nacks, "audio", s.audioSamples); fflush(stdout) }
            }
        }
    }
}

/// A small label that never intercepts input.
private final class Badge: NSView {
    private let label = NSTextField(labelWithString: "")

    var text: String {
        get { label.stringValue }
        set {
            label.stringValue = newValue
            label.sizeToFit()
            label.setFrameOrigin(NSPoint(x: 10, y: 5))
            setFrameSize(NSSize(width: label.frame.width + 20, height: label.frame.height + 10))
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.7).cgColor
        layer?.cornerRadius = 6
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.textColor = .white
        addSubview(label)
        autoresizingMask = [.minYMargin]
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct ConnectionOverlay: View {
    @ObservedObject var session: RemoteSession
    @State private var passcode = ""

    var body: some View {
        VStack(spacing: 16) {
            switch session.state {
            case .connecting(let text):
                ProgressView()
                Text(text).multilineTextAlignment(.center)
            case .needsPasscode(let problem):
                Text("Enter the access code").font(.headline)
                Text("On the other computer, open TailRemote and find the 6-character code under Direct Network, "
                    + "or paste its Copy Link here. The address in a browser doesn’t include the code.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                if let problem { Text(problem).foregroundStyle(.red) }
                TextField("Access code or link", text: $passcode)
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                    .onSubmit(submit)
                Button("Connect", action: submit).keyboardShortcut(.defaultAction).disabled(passcode.isEmpty)
            case .reverseControl:
                Text("That desktop is currently controlling this Mac.")
                Button("Control It Instead") { session.connect(switchDirection: true) }
            case .failed(let reason):
                Text(reason).multilineTextAlignment(.center).textSelection(.enabled)
                Button("Reconnect") { session.connect() }.keyboardShortcut(.defaultAction)
            case .streaming, .recovering:
                EmptyView()
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.75))
        .environment(\.colorScheme, .dark)
    }

    private func submit() {
        let code = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        passcode = ""
        session.submit(passcode: code)
    }
}
