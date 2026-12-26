import AppKit
import XCTest
@testable import TailRemoteKit
@testable import TailRemoteViewer

/// Runs the viewer's session and input view against FakeHost, i.e. the real TailRTC host engine.
@MainActor
final class EndToEndTests: XCTestCase {
    private final class Host {
        let process = Process()
        let address: HostAddress
        private let logURL: URL

        init(port: Int, codec: String, passcode: String = "TEST42", environment: [String: String] = [:]) throws {
            let bin = Bundle(for: EndToEndTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("FakeHost")
            logURL = FileManager.default.temporaryDirectory.appendingPathComponent("fakehost-\(UUID().uuidString).log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            process.executableURL = bin
            process.arguments = ["\(port)", codec, "1280", "720", "60"]
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
            process.standardOutput = try FileHandle(forWritingTo: logURL)
            try process.run()
            address = HostAddress("http://127.0.0.1:\(port)/t/\(passcode)")!
        }

        var log: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }
        var inputs: [String] { log.split(separator: "\n").filter { $0.hasPrefix("input ") }.map { String($0.dropFirst(6)) } }

        func stop() {
            process.terminate()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: logURL)
        }
    }

    override func setUp() async throws { await MainActor.run { Settings.registerDefaults() } }

    private func wait(_ what: String, timeout: TimeInterval = 10, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out: \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func start(_ host: Host) async throws -> RemoteSession {
        try await wait("host listening") { host.log.contains("FakeHost http") }
        try await Task.sleep(for: .milliseconds(150))
        return RemoteSession(address: host.address)
    }

    private func checkStream(port: Int, codec: String) async throws {
        let host = try Host(port: port, codec: codec)
        defer { host.stop(); Passcodes.delete(host.address.origin); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        let sink = FrameSink()
        var size = CGSize.zero
        sink.onSizeChange = { size = $0 }
        session.onFrame = { sink.show($0) }
        session.connect()
        try await wait("streaming \(codec)") { session.state == .streaming }
        try await wait("video-ready") { host.inputs.contains("video-ready") }
        try await Task.sleep(for: .seconds(3))
        let maybe = await session.statistics()
        let s = try XCTUnwrap(maybe)
        print("\(codec):", s)
        XCTAssertEqual(s.codec, codec)
        XCTAssertEqual(size, CGSize(width: 1280, height: 720))
        XCTAssertGreaterThan(s.fps, 50)
        XCTAssertGreaterThan(s.decoded, 120)
        XCTAssertLessThan(s.decodeMs, 16)
        XCTAssertGreaterThan(s.audioSamples, 48_000)
        XCTAssertNotEqual(sink.layer.sampleBufferRenderer.status, .failed)
    }

    func testStreamsHEVC() async throws { try await checkStream(port: 17991, codec: "H265") }
    func testStreamsH264() async throws { try await checkStream(port: 17992, codec: "H264") }

    func testInputAndCursor() async throws {
        let host = try Host(port: 17993, codec: "H265")
        defer { host.stop(); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        var cursor: HostMessage?
        session.onCursor = { cursor = $0 }

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1281, height: 721), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = VideoView(frame: window.contentLayoutRect)
        window.contentView = view
        view.session = session
        session.onFrame = { [sink = view.sink] in sink.show($0) }
        session.connect()
        try await wait("streaming") { session.state == .streaming && view.videoSize.width > 0 }
        try await wait("cursor") { cursor == .cursorShape("text") }

        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func key(_ type: NSEvent.EventType, _ code: UInt16, _ flags: UInt = 0) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .init(rawValue: flags), timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: type == .flagsChanged ? "" : "q",
                             charactersIgnoringModifiers: type == .flagsChanged ? "" : "q", isARepeat: false, keyCode: code)!
        }
        func hex(_ s: String) -> String { s.utf8.map { String(format: "%02x", $0) }.joined() }

        // Hover to the centre: a lossy move that is repeated until settled.
        view.mouseMoved(with: mouse(.mouseMoved, 640.5, 360.5))
        try await wait("settled hover") { host.inputs.filter { $0.hasPrefix("0100") }.count >= 5 }

        view.mouseDown(with: mouse(.leftMouseDown, 640.5, 360.5))
        view.mouseUp(with: mouse(.leftMouseUp, 640.5, 360.5))
        // ⌘Q must go to the host, not quit the viewer.
        let command = NSEvent.ModifierFlags.command.rawValue | 0x8
        view.flagsChanged(with: key(.flagsChanged, 0x37, command))
        XCTAssertTrue(view.performKeyEquivalent(with: key(.keyDown, 0x0C, command)))
        // ⌃⌥⌘ chords belong to this app's menu.
        let local = NSEvent.ModifierFlags([.control, .option, .command]).rawValue
        XCTAssertFalse(view.performKeyEquivalent(with: key(.keyDown, 0x03, local)))
        // Losing focus releases both held keys.
        view.releaseAll()

        let q = "04" + hex("KeyQ"), meta = "08" + hex("MetaLeft")
        let expected = ["050800" + meta, "050800" + q, "060000" + q, "060000" + meta]
        try await wait("keys") { host.inputs.contains(expected.last!) }
        XCTAssertEqual(host.inputs.filter { $0.hasPrefix("05") || $0.hasPrefix("06") }, expected)
        let buttons = host.inputs.filter { $0.hasPrefix("02") || $0.hasPrefix("03") }
        XCTAssertEqual(buttons.map { String($0.prefix(6)) }, ["020000", "030000"])
        for b in buttons {
            // Little-endian 16-bit coordinates, close to the centre of the display.
            let raw = b.dropFirst(6).prefix(8), n = UInt32(raw, radix: 16)!.byteSwapped
            XCTAssertEqual(Double(n & 0xFFFF) / 65535, 0.5, accuracy: 0.01)
            XCTAssertEqual(Double(n >> 16) / 65535, 0.5, accuracy: 0.01)
        }
    }

    func testWrongPasscodeThenRetry() async throws {
        let host = try Host(port: 17994, codec: "H264", passcode: "WRONG1")
        defer { host.stop(); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        session.connect()
        try await wait("rejected") { session.state == .needsPasscode("Incorrect passcode.") }
        session.submit(passcode: "TEST42")
        try await wait("streaming") { session.state == .streaming }
    }

    func testPastedShareLinkUnlocks() async throws {
        let host = try Host(port: 17997, codec: "H264", passcode: "WRONG1")
        defer { host.stop(); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        session.connect()
        try await wait("rejected") { session.state == .needsPasscode("Incorrect passcode.") }
        session.submit(passcode: host.address.origin + "/t/TEST42")
        try await wait("streaming") { session.state == .streaming }
    }

    func testGameMouseSendsOnlyMotion() async throws {
        let host = try Host(port: 17989, codec: "H264")
        defer { host.stop(); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        let view = VideoView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        view.session = session
        session.connect()
        try await wait("streaming") { session.state == .streaming && session.input != nil }
        XCTAssertEqual(session.host?.relativeMouse, true)

        func event(_ type: CGEventType, _ button: CGMouseButton = .left, dx: Int64 = 0, dy: Int64 = 0) -> NSEvent {
            let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button)!
            e.setIntegerValueField(.mouseEventDeltaX, value: dx)
            e.setIntegerValueField(.mouseEventDeltaY, value: dy)
            return NSEvent(cgEvent: e)!
        }
        // The test must not lock the pointer of whoever is using this Mac.
        view.setGameMouse(true, lockingPointer: false)
        for _ in 0..<200 { view.handleGameMouse(event(.mouseMoved, dx: 5, dy: -3)) }
        view.handleGameMouse(event(.rightMouseDown, .right))
        view.handleGameMouse(event(.rightMouseDragged, .right, dx: -7, dy: 2))
        view.handleGameMouse(event(.leftMouseDown))
        view.handleGameMouse(event(.leftMouseUp))
        view.setGameMouse(false)

        try await wait("right button released") { host.inputs.contains("0a000200") }
        var dx = 0, dy = 0
        for m in host.inputs where m.hasPrefix("09") {
            let b = stride(from: 0, to: 12, by: 2).map { i -> UInt8 in
                let s = m.index(m.startIndex, offsetBy: i)
                return UInt8(m[s..<m.index(s, offsetBy: 2)], radix: 16)!
            }
            dx += Int(Int16(bitPattern: UInt16(b[2]) | UInt16(b[3]) << 8))
            dy += Int(Int16(bitPattern: UInt16(b[4]) | UInt16(b[5]) << 8))
        }
        XCTAssertEqual(dx, 200 * 5 - 7)
        XCTAssertEqual(dy, 200 * -3 + 2)
        XCTAssertEqual(host.inputs.filter { $0.hasPrefix("0a") }, ["0a000201", "0a000001", "0a000000", "0a000200"])
        XCTAssertFalse(host.inputs.contains { ["01", "02", "03"].contains($0.prefix(2)) }, "absolute positions must not be sent")
    }

    private func checkEdgeControl(port: Int, environment: [String: String]) async throws {
        let host = try Host(port: port, codec: "H264", environment: environment)
        let saved = (Settings.edgeHost, Settings.edgeSide)
        Settings.edgeHost = host.address.origin
        Settings.edgeSide = .left
        Passcodes.save("TEST42", for: host.address.origin)
        let control = EdgeControl()
        control.usesRealPointer = false // Must not take the mouse of whoever is using this Mac.
        defer {
            control.drop()
            (Settings.edgeHost, Settings.edgeSide) = saved
            Settings.forget(origin: host.address.origin)
            host.stop()
        }
        try await wait("host listening") { host.log.contains("FakeHost http") }
        try await Task.sleep(for: .milliseconds(150))

        func mouse(_ type: CGEventType, _ dx: Int64 = 0, _ dy: Int64 = 0) -> Bool {
            let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left)!
            e.setIntegerValueField(.mouseEventDeltaX, value: dx)
            e.setIntegerValueField(.mouseEventDeltaY, value: dy)
            return control.handle(type, e)
        }
        func key(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags = []) -> Bool {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            e.flags = flags
            return control.handle(down ? .keyDown : .keyUp, e)
        }

        XCTAssertFalse(mouse(.mouseMoved, -5), "input stays here until the edge is crossed")
        let begin = Date()
        control.crossForTesting(fraction: 0.5)
        try await wait("control taken over") { control.isRemote }
        print("crossing with a new connection took \(Date().timeIntervalSince(begin)) s")
        // Enters at the right edge, half way down.
        try await wait("entry position") { host.inputs.contains { $0.hasPrefix("0100ffff") } }

        XCTAssertTrue(mouse(.mouseMoved, -640, 0))
        XCTAssertTrue(mouse(.leftMouseDown))
        XCTAssertTrue(mouse(.leftMouseUp))
        XCTAssertTrue(key(0, true))
        XCTAssertTrue(key(0, false))
        try await wait("click and key") { host.inputs.contains { $0.hasPrefix("0600") } }
        let press = try XCTUnwrap(host.inputs.first { $0.hasPrefix("0200") })
        let x = UInt16(press.dropFirst(6).prefix(4), radix: 16)!.byteSwapped
        XCTAssertEqual(Double(x) / 65535, 0.5, accuracy: 0.01, "clicks land where the pointer was moved")
        XCTAssertEqual(host.log.contains("event video started"), !environment.isEmpty, "video only from old hosts")

        // A held key is released when the pointer is pushed back, and input stays here again.
        XCTAssertTrue(key(1, true))
        _ = mouse(.mouseMoved, 700, 0)
        _ = mouse(.mouseMoved, 60, 0)
        XCTAssertFalse(control.isRemote)
        XCTAssertFalse(key(1, false))
        try await wait("held key released") { host.inputs.contains { $0.hasPrefix("06") && $0.hasSuffix("4b657953") } }

        // The connection is kept, so the next crossing is immediate, and the shortcut returns.
        control.crossForTesting(fraction: 0.2)
        XCTAssertTrue(control.isRemote)
        XCTAssertTrue(key(0x7C, true, [.maskControl, .maskAlternate, .maskCommand]))
        XCTAssertFalse(control.isRemote)

        // Losing the host gives the mouse and keyboard back.
        control.crossForTesting(fraction: 0.2)
        XCTAssertTrue(control.isRemote)
        host.process.terminate()
        let lost = Date()
        try await wait("control returned") { !control.isRemote }
        XCTAssertLessThan(Date().timeIntervalSince(lost), 4)
        print("control returned \(Date().timeIntervalSince(lost)) s after the host died")
    }

    func testEdgeControl() async throws { try await checkEdgeControl(port: 17987, environment: [:]) }
    func testEdgeControlWithOldHost() async throws { try await checkEdgeControl(port: 17988, environment: ["OLDHOST": "1"]) }

    func testSwitchesAudioOutputWhileStreaming() async throws {
        let saved = Settings.audioOutput
        defer { Settings.audioOutput = saved }
        Settings.audioOutput = nil
        let host = try Host(port: 17990, codec: "H264")
        defer { host.stop(); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        session.connect()
        try await wait("streaming") { session.state == .streaming }
        try await wait("playing") { AudioOutput.shared.isPlaying }
        XCTAssertNil(AudioOutput.shared.currentDevice)

        func samplesPlayed(during seconds: Double) async throws -> Int {
            let before = await session.statistics()?.audioSamples ?? 0
            try await Task.sleep(for: .seconds(seconds))
            return (await session.statistics()?.audioSamples ?? 0) - before
        }
        let devices = AudioOutputDevice.all()
        print("audio outputs: \(devices.map(\.name))")
        try XCTSkipIf(devices.isEmpty, "This Mac has no audio output")
        for device in devices {
            Settings.audioOutput = (device.uid, device.name)
            AudioOutput.shared.applySelection()
            try await wait("switched to \(device.name)") { AudioOutput.shared.currentDevice == device.id && AudioOutput.shared.isPlaying }
            // WebRTC only produces samples when the device asks for them.
            let samples = try await samplesPlayed(during: 1.5)
            print("\(device.name): \(samples) samples")
            XCTAssertGreaterThan(samples, 48_000)
        }
        // An unplugged device falls back to the system output.
        Settings.audioOutput = ("missing", "Missing")
        AudioOutput.shared.applySelection()
        try await wait("fallback") { AudioOutput.shared.currentDevice == nil && AudioOutput.shared.isPlaying }
        let samples = try await samplesPlayed(during: 1.5)
        XCTAssertGreaterThan(samples, 48_000)
        XCTAssertEqual(session.state, .streaming)
    }

    private func longestFreeze(port: Int, seconds: Double, environment: [String: String]) async throws -> Double {
        let host = try Host(port: port, codec: "H265", environment: environment)
        defer { host.stop(); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        let frames = Counter()
        session.onFrame = { _ in frames.add() }
        session.connect()
        try await wait("streaming") { session.state == .streaming }
        var longest = 0.0, since = Date(), seen = frames.value
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try await Task.sleep(for: .milliseconds(100))
            if frames.value != seen { since = Date() }
            seen = frames.value
            longest = max(longest, Date().timeIntervalSince(since))
        }
        print("longest freeze \(longest) s, frames \(seen), connections \(host.log.components(separatedBy: "/api/offer").count - 1)")
        return longest
    }

    /// Bad frames plus a host that never sends the requested keyframe used to freeze the picture for minutes.
    func testPictureRecoversWithoutKeyframes() async throws {
        let freeze = try await longestFreeze(port: 17998, seconds: 20, environment: [
            "NOISY": "1", "BITRATE": "30", "LOSS": "3", "SKIP": "90", "NOKEY": "1"])
        XCTAssertLessThan(freeze, 5)
    }

    func testPictureRecoversWhenHostStopsSendingVideo() async throws {
        let freeze = try await longestFreeze(port: 17999, seconds: 15, environment: ["MUTEVIDEO": "200"])
        XCTAssertLessThan(freeze, 6)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// Hover uses the lossy channel, where a routing or ICE problem shows up as missing moves.
    func testHoverMovesArrive() async throws {
        let host = try Host(port: 17996, codec: "H265")
        defer { host.stop(); Settings.forget(origin: host.address.origin) }
        let session = try await start(host)
        defer { session.close() }
        session.connect()
        try await wait("streaming") { session.state == .streaming }
        // Path selection may still change once right after connecting.
        try await Task.sleep(for: .seconds(1))
        let count = 400
        for i in 0..<count {
            session.input?.move(to: RemotePoint(x: Double(i) / Double(count), y: 0.5), modifiers: [], dragging: false)
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(500))
        let received = Set(host.inputs.filter { $0.hasPrefix("0100") }.map { UInt32($0.suffix(8), radix: 16)!.byteSwapped })
        let sent = Int(received.max() ?? 0)
        print("hover moves: \(received.count) of \(sent) arrived")
        XCTAssertGreaterThanOrEqual(sent, count)
        XCTAssertGreaterThan(Double(received.count), Double(sent) * 0.98)
    }

    func testReconnectsAfterHostRestart() async throws {
        let host = try Host(port: 17995, codec: "H265")
        let session = try await start(host)
        defer { session.close(); Settings.forget(origin: host.address.origin) }
        session.connect()
        try await wait("streaming") { session.state == .streaming }
        host.stop()
        try await wait("noticed", timeout: 15) { session.state != .streaming }
        let second = try Host(port: 17995, codec: "H265")
        defer { second.stop() }
        try await wait("recovered", timeout: 25) { session.state == .streaming }
    }
}
