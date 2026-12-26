import AppKit
import TailRemoteKit
import WebRTC
import WebRTCAudioDevice

/// One viewer's connection to a host: signaling, WebRTC, reconnects and clipboard.
@MainActor
final class RemoteSession: ObservableObject {
    enum State: Equatable {
        case connecting(String)
        case streaming
        /// Restarting a stuck stream; the last picture stays on screen.
        case recovering
        case needsPasscode(String?)
        case reverseControl
        case failed(String)
    }

    @Published private(set) var state: State = .connecting("Connecting…")
    @Published private(set) var host: HostStatus?
    private(set) var displayID: String?
    private(set) var input: InputSender?

    let address: HostAddress
    let client: HostClient
    var onFrame: (@Sendable (RTCVideoFrame) -> Void)?
    var onCursor: ((HostMessage) -> Void)?
    var onHostChanged: (() -> Void)?
    /// Whether the newest frames are really on screen; nil when that cannot be told.
    var isPresenting: (() -> Bool?)?
    var onResetDisplay: (() -> Void)?

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return TRMakePeerConnectionFactory(DecoderFactory(), AudioOutput.shared) as! RTCPeerConnectionFactory
    }()
    private static let reconnectDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 3.5, 5]
    private static let reconnectLimit: TimeInterval = 120

    private var peer: Peer?
    private var sessionID: String?
    private var generation = 0
    private var attempts = 0
    private var outageStart: Date?
    private var retry: Task<Void, Never>?
    private var firstFrameWatchdog: Task<Void, Never>?
    private var pictureWatchdog: Task<Void, Never>?
    private var stalls: [Date] = []
    /// Set when HEVC keeps getting stuck on this host.
    private var avoidsHEVC = false
    private var keyframeObserver: NSObjectProtocol?
    private var passcode: String?
    private var authenticated = false
    private var syncedPasteboard = -1

    /// Keyboard, mouse and clipboard only; `streaming` then means that input is accepted.
    let controlOnly: Bool

    init(address: HostAddress, controlOnly: Bool = false) {
        self.address = address
        self.controlOnly = controlOnly
        client = HostClient(address: address)
        passcode = address.passcode ?? Passcodes.load(address.origin)
        displayID = controlOnly ? nil : Settings.displayID(for: address.origin)
        keyframeObserver = NotificationCenter.default.addObserver(forName: HEVCDecoder.needsKeyframe, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.peer?.sendText("request-keyframe") }
        }
    }

    deinit { if let keyframeObserver { NotificationCenter.default.removeObserver(keyframeObserver) } }

    // MARK: Lifecycle

    /// Starts over at the user's request.
    func connect(switchDirection: Bool = false) {
        outageStart = nil
        attempts = 0
        begin(switchDirection: switchDirection)
    }

    /// Accepts the bare code or a whole share link.
    func submit(passcode text: String) {
        passcode = text.contains("/") ? HostAddress(text)?.passcode ?? text : text
        authenticated = false
        connect()
    }

    func close() {
        generation += 1
        tearDown()
    }

    private func begin(switchDirection: Bool = false, recovering: Bool = false) {
        generation += 1
        let current = generation
        tearDown()
        state = recovering ? .recovering : .connecting("Connecting to \(host?.name ?? address.hostName)…")
        Task {
            do {
                try await establish(current, switchDirection: switchDirection)
            } catch {
                guard current == generation else { return }
                handle(error)
            }
        }
    }

    private func establish(_ current: Int, switchDirection: Bool) async throws {
        if let passcode, !authenticated {
            try await client.authenticate(passcode: passcode)
            authenticated = true
            Passcodes.save(passcode, for: address.origin)
        }
        let status = try await client.status()
        guard current == generation else { return }
        host = status
        if !controlOnly { Settings.remember(origin: address.origin, name: status.name) }
        guard let display = status.display(preferring: displayID) else {
            throw HostError(status: 404, code: nil, message: "\(status.name) has no display to show.", authRequired: false)
        }
        displayID = display.id
        onHostChanged?()

        let peer = Peer(factory: Self.factory, audio: Settings.audio && !controlOnly)
        self.peer = peer
        input = peer.sender
        wire(peer, current)

        var request = OfferRequest(sdp: try await peer.makeOffer(), displayID: display.id, fps: Settings.fps,
                                   audio: Settings.audio, clientId: Settings.clientID)
        let hostHasHEVC = status.codecs?.contains("H265") == true
        switch Settings.codec {
        case .auto: request.preferredCodec = hostHasHEVC && !avoidsHEVC ? "H265" : "H264"
        case let codec: request.codec = codec.rawValue
        }
        request.hevcLevel = DecoderFactory.hevcLevel
        if Settings.dataSaver { request.maxBitrateMbps = 3 }
        if switchDirection { request.switchDirection = true }
        if controlOnly {
            // Hosts without input-only sessions insist on streaming; keep that as small as they allow.
            request.inputOnly = true
            request.audio = false
            request.fps = 30
            request.maxBitrateMbps = 1
            (request.maxWidth, request.maxHeight) = (320, 320)
            (request.codec, request.preferredCodec, request.hevcLevel) = ("H264", nil, nil)
        }

        let answer = try await client.offer(request)
        guard current == generation else {
            // Superseded while waiting; do not leave an orphaned capture running on the host.
            await client.endSession(answer.sessionID)
            return
        }
        sessionID = answer.sessionID
        try await peer.accept(answer: answer.sdp)
    }

    private func tearDown() {
        retry?.cancel()
        firstFrameWatchdog?.cancel()
        pictureWatchdog?.cancel()
        input?.stop()
        input = nil
        peer?.close()
        peer = nil
        if let id = sessionID {
            sessionID = nil
            let client = client
            Task.detached { await client.endSession(id) }
        }
    }

    private func handle(_ error: Error) {
        tearDown()
        if let error = error as? HostError {
            if error.authRequired {
                let rejected = passcode != nil
                authenticated = false
                if error.status == 401 {
                    passcode = nil
                    if rejected { Passcodes.delete(address.origin) }
                }
                state = .needsPasscode(rejected ? error.message : nil)
                return
            }
            if error.code == "reverse-control" { state = .reverseControl; return }
            if error.isPermanent { state = .failed(error.message); return }
        }
        reconnect(reason: error.localizedDescription)
    }

    private func reconnect(reason: String) {
        Log.write("reconnecting: \(reason)")
        generation += 1
        tearDown()
        let start = outageStart ?? Date()
        outageStart = start
        guard Date().timeIntervalSince(start) < Self.reconnectLimit else {
            state = .failed(reason)
            return
        }
        let delay = Self.reconnectDelays[min(attempts, Self.reconnectDelays.count - 1)]
        attempts += 1
        state = .connecting("Reconnecting to \(host?.name ?? address.hostName)…\n\(reason)")
        retry = Task {
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { begin() }
        }
    }

    // MARK: Peer events

    private func wire(_ peer: Peer, _ current: Int) {
        let onFrame = onFrame
        peer.renderer.onFrame = { onFrame?($0) }
        if !controlOnly { peer.renderer.onFirstFrame = { [weak self, weak peer] in
            Task { @MainActor in
                guard let self, current == self.generation else { return }
                self.firstFrameWatchdog?.cancel()
                self.attempts = 0
                self.outageStart = nil
                self.state = .streaming
                peer?.sendText("video-ready")
                Log.write("streaming from \(self.host?.platform ?? "?") host")
                if let peer { self.watchPicture(peer) }
            }
        } }
        peer.onEvent = { [weak self] event in
            Task { @MainActor in
                guard let self, current == self.generation else { return }
                self.receive(event)
            }
        }
    }

    /// Restarts the stream when the picture stops for any reason while the connection itself is fine.
    ///
    /// After a lost or bad frame libwebrtc waits for a keyframe. Some host encoders ignore the request,
    /// and their next regular HEVC keyframe is up to two minutes away. A new session always starts with one.
    private func watchPicture(_ peer: Peer) {
        pictureWatchdog?.cancel()
        // Back off when restarting does not help, so a poor network is not made worse.
        stalls = stalls.filter { $0.timeIntervalSinceNow > -60 }
        let patience = 4 + 4 * max(0, stalls.count - 1)
        pictureWatchdog = Task { [weak self] in
            var history = [await peer.statistics()]
            var quiet = 0, unseen = 0, tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                let now = await peer.statistics()
                guard !Task.isCancelled, let self else { return }
                history = history.suffix(patience) + [now]
                let last = history[history.count - 2], first = history[0]
                tick += 1
                // A still desktop may send nothing, but every host answers a keyframe request with a picture.
                quiet = now.decoded == last.decoded ? quiet + 1 : 0
                if quiet > 0, quiet % 2 == 0 { peer.sendText("request-keyframe") }
                let silent = quiet >= patience + 4
                // Data keeps flowing but (almost) nothing can be decoded.
                let undecodable = history.count > patience && now.bytes - first.bytes > 20_000 && now.decoded - first.decoded < 2
                // Decoded frames no longer reach the screen.
                let presenting = self.isPresenting?()
                unseen = now.decoded - last.decoded > 5 && presenting == false ? unseen + 1 : 0

                if tick % 20 == 0 { Log.write("shown: \(presenting.map { "\($0)" } ?? "unknown"), \(now)") }

                if unseen == 4 {
                    Log.write("frames decoded but not shown, resetting the display")
                    self.onResetDisplay?()
                }
                if silent || undecodable || unseen >= 8 {
                    self.restartStuckStream(now, silent ? "no frames arrive" : undecodable ? "frames cannot be decoded" : "frames not shown")
                    return
                }
            }
        }
    }

    private func restartStuckStream(_ s: StreamStatistics, _ reason: String) {
        stalls.append(Date())
        if stalls.count >= 2, s.codec == "H265", Settings.codec == .auto { avoidsHEVC = true }
        Log.write("picture stuck (\(reason)), restarting\(avoidsHEVC ? " with H264" : ""): \(s)")
        begin(recovering: true)
    }

    private func receive(_ event: Peer.Event) {
        switch event {
        case .inputReady:
            guard controlOnly else { return }
            attempts = 0
            outageStart = nil
            state = .streaming
            Log.write("controlling \(host?.platform ?? "?") host")
        case .connected:
            guard !controlOnly else { return }
            // Keyframes can be lost right after connecting; nudge once, then start over.
            firstFrameWatchdog?.cancel()
            firstFrameWatchdog = Task {
                for step in 0..<2 {
                    try? await Task.sleep(for: .seconds(step == 0 ? 1.5 : 3.5))
                    if Task.isCancelled || state == .streaming { return }
                    if step == 0 { peer?.sendText("request-keyframe") } else { reconnect(reason: "No picture received.") }
                }
            }
        case .lost:
            reconnect(reason: "Connection lost.")
        case .drained:
            input?.channelDrained()
        case .message(let message):
            receive(message)
        }
    }

    private func receive(_ message: HostMessage) {
        switch message {
        case .cursorShape, .cursorEmbedded:
            onCursor?(message)
        case .clipboardText(let text):
            if let text { setPasteboard(text) } else {
                Task { if let text = try? await client.clipboardText() { setPasteboard(text) } }
            }
        case .displayConfigurationChanged:
            Task { await refreshDisplays() }
        case .sessionLocked:
            stop("The remote session is locked.")
        case .directionSwitched:
            stop("The other desktop is now controlling this one.")
        case .sessionReplaced:
            stop("Another device took over this session.")
        case .unhandled:
            break
        }
    }

    private func stop(_ reason: String) {
        generation += 1
        tearDown()
        state = .failed(reason)
    }

    // MARK: Displays

    func select(display id: String) {
        guard id != displayID else { return }
        displayID = id
        Settings.setDisplayID(id, for: address.origin)
        guard let sessionID, state == .streaming else { connect(); return }
        Task {
            do { try await client.switchDisplay(session: sessionID, to: id) } catch { connect() }
        }
    }

    private func refreshDisplays() async {
        let current = generation
        guard !controlOnly, let status = try? await client.status(), current == generation else { return }
        host = status
        onHostChanged?()
        if !status.displays.contains(where: { $0.id == displayID }) { connect() }
    }

    // MARK: Clipboard

    /// Uploads local text right before a paste shortcut, so the host pastes what was copied here.
    func syncClipboardForPaste() {
        let board = NSPasteboard.general
        guard board.changeCount != syncedPasteboard, let text = board.string(forType: .string) else { return }
        let count = board.changeCount
        input?.holdInput { [weak self, client] in
            guard (try? await client.setClipboard(text: text)) != nil else { return }
            await MainActor.run { self?.syncedPasteboard = count }
        }
    }

    /// Like a paste, but happens by itself, so passwords marked as such by password managers stay here.
    func syncClipboardOnEntry() {
        guard NSPasteboard.general.types?.contains(.init("org.nspasteboard.ConcealedType")) != true else { return }
        syncClipboardForPaste()
    }

    private func setPasteboard(_ text: String) {
        guard !text.isEmpty else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
        syncedPasteboard = board.changeCount
    }

    // MARK: Statistics

    func statistics() async -> StreamStatistics? {
        guard let peer, state == .streaming else { return nil }
        return await peer.statistics()
    }
}
