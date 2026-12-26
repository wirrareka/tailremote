import XCTest
@testable import TailRemoteKit

final class KitTests: XCTestCase {
    func testPointerFrames() {
        let p = RemotePoint(x: 1, y: 0.5)
        XCTAssertEqual([UInt8](InputFrame.move(p, modifiers: [.shift, .command], sequence: 0x01020304)),
                       [1, 9, 0xFF, 0xFF, 0x00, 0x80, 4, 3, 2, 1])
        XCTAssertEqual([UInt8](InputFrame.button(2, down: false, at: p, modifiers: [], sequence: 1)),
                       [3, 0, 2, 0xFF, 0xFF, 0x00, 0x80, 1, 0, 0, 0])
        XCTAssertEqual(InputFrame.wheel(dx: 0, dy: 1, at: p, modifiers: []).count, 15)
        XCTAssertEqual([UInt8](InputFrame.wheel(dx: 0, dy: 1, at: p, modifiers: []).suffix(4)), [0, 0, 0x80, 0x3F])
        XCTAssertEqual([UInt8](InputFrame.relativeMove(dx: 5, dy: -3, modifiers: .shift)), [9, 1, 5, 0, 0xFD, 0xFF])
        XCTAssertEqual([UInt8](InputFrame.relativeButton(2, down: true, modifiers: [])), [10, 0, 2, 1])
        XCTAssertEqual([UInt8](InputFrame.wheel(dx: 0, dy: 1, at: nil, modifiers: []).prefix(3)), [4, 0, 1])
        XCTAssertEqual(InputFrame.magnify(.end, amount: .nan, at: p).count, 11)
        XCTAssertEqual(RemotePoint(x: -3, y: .nan), RemotePoint(x: 0, y: 0))
    }

    func testKeyFrame() {
        XCTAssertEqual([UInt8](InputFrame.key("KeyA", down: true, modifiers: .command, isRepeat: true)!),
                       [5, 8, 1, 4] + Array("KeyA".utf8))
        XCTAssertNil(InputFrame.key("", down: true, modifiers: [], isRepeat: false))
        XCTAssertNil(InputFrame.key(String(repeating: "x", count: 256), down: true, modifiers: [], isRepeat: false))
    }

    func testKeyCodes() {
        // Spot checks against Carbon's kVK_ constants, including the ends of the table.
        let expected: [UInt16: String] = [0x00: "KeyA", 0x0D: "KeyW", 0x24: "Enter", 0x30: "Tab", 0x31: "Space",
            0x35: "Escape", 0x37: "MetaLeft", 0x36: "MetaRight", 0x3B: "ControlLeft", 0x3F: "Fn", 0x52: "Numpad0",
            0x60: "F5", 0x67: "F11", 0x6F: "F12", 0x73: "Home", 0x7A: "F1", 0x7B: "ArrowLeft", 0x7E: "ArrowUp"]
        for (key, code) in expected { XCTAssertEqual(KeyCodes.code(for: key), code) }
        XCTAssertNil(KeyCodes.code(for: 0x34))
        XCTAssertNil(KeyCodes.code(for: 0x7F))
        XCTAssertEqual(Modifiers([.control, .shift]).swappingControlAndCommand, [.command, .shift])
    }

    func testHostMessages() {
        XCTAssertEqual(HostMessage(binary: Data([0x10, 1])), .cursorEmbedded(true))
        XCTAssertEqual(HostMessage(binary: Data([0x11, 4] + Array("text".utf8))), .cursorShape("text"))
        XCTAssertEqual(HostMessage(binary: Data([0x12, 0, 2, 0, 0, 0] + Array("hi".utf8))), .clipboardText("hi"))
        XCTAssertEqual(HostMessage(binary: Data([0x12, 1, 0, 0, 0, 0])), .clipboardText(nil))
        XCTAssertEqual(HostMessage(text: "session-replaced"), .sessionReplaced)
        // Truncated or hostile lengths must be rejected, not crash.
        for bad: [UInt8] in [[], [0x10], [0x11, 9, 65], [0x12, 0, 0xFF, 0xFF, 0xFF, 0xFF], [0x99]] {
            XCTAssertNil(HostMessage(binary: Data(bad)))
        }
    }

    func testAddresses() {
        let cases: [(String, String?, String?)] = [
            ("https://mac.tail1.ts.net:7443/", "https://mac.tail1.ts.net:7443", nil),
            ("mac.tail1.ts.net", "https://mac.tail1.ts.net:7443", nil),
            ("192.168.1.5", "http://192.168.1.5:7444", nil),
            ("192.168.1.5:9000", "http://192.168.1.5:9000", nil),
            ("100.64.0.3:7443", "https://100.64.0.3:7443", nil),
            ("studio.local", "http://studio.local:7444", nil),
            ("http://192.168.1.5:7444/t/AB12CD", "http://192.168.1.5:7444", "AB12CD"),
            ("http://192.168.1.5:7444/?token=xyz", "http://192.168.1.5:7444", "xyz"),
            ("https://host.example:443", "https://host.example", nil),
            ("ftp://x", nil, nil), ("  ", nil, nil),
        ]
        for (input, origin, code) in cases {
            XCTAssertEqual(HostAddress(input)?.origin, origin, input)
            XCTAssertEqual(HostAddress(input)?.passcode, code, input)
        }
    }

    func testHEVCParsing() {
        let vps: [UInt8] = [32 << 1, 1, 7], sps: [UInt8] = [33 << 1, 1, 8], pps: [UInt8] = [34 << 1, 1, 9]
        let idr: [UInt8] = [19 << 1, 1, 0, 0, 3, 1, 5], idr2: [UInt8] = [19 << 1, 1, 6]
        let long: [UInt8] = [0, 0, 0, 1], short: [UInt8] = [0, 0, 1]
        let unit = HEVC.parse(Data(long + vps + long + sps + short + pps + long + idr + short + idr2))
        XCTAssertEqual(unit.parameterSets, [Data(vps), Data(sps), Data(pps)])
        XCTAssertTrue(unit.isKeyframe)
        XCTAssertEqual([UInt8](unit.payload), [0, 0, 0, 7] + idr + [0, 0, 0, 3] + idr2)
        XCTAssertFalse(HEVC.parse(Data(long + [1 << 1, 1, 4])).isKeyframe)
        XCTAssertEqual(HEVC.parse(Data()).payload.count, 0)
    }

    func testStereo() {
        let sdp = "a=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10\r\na=fmtp:96 apt=1\r\n"
        XCTAssertEqual(SDP.requestingStereo(sdp),
                       "a=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10;stereo=1\r\na=fmtp:96 apt=1\r\n")
    }

    func testDiscoveryParsing() {
        let json = #"{"Peer":{"a":{"DNSName":"mac.t.ts.net.","OS":"macOS","Online":true},"b":{"DNSName":"phone.t.ts.net.","OS":"iOS","Online":true},"c":{"DNSName":"off.t.ts.net.","OS":"linux","Online":false}}}"#
        XCTAssertEqual(TailscaleDiscovery.candidates(from: Data(json.utf8)).map(\.address.origin), ["https://mac.t.ts.net:7443"])
        XCTAssertEqual(LANDiscovery.host(service: "s", txt: ["name": "Studio", "host": "10.0.0.2", "port": "7444", "scheme": "http"])?.address.origin, "http://10.0.0.2:7444")
        XCTAssertNil(LANDiscovery.host(service: "s", txt: [:]))
    }
}

final class ScreenEdgeTests: XCTestCase {
    // A main screen with a second one on its right, slightly lower.
    let layout = EdgeLayout(screens: [CGRect(x: 0, y: 0, width: 2560, height: 1440), CGRect(x: 2560, y: 200, width: 1440, height: 900)])

    func testFindsOnlyOuterEdges() throws {
        XCTAssertEqual(try XCTUnwrap(layout.fraction(at: CGPoint(x: 0, y: 720), side: .left)), 0.5, accuracy: 0.001)
        XCTAssertNil(layout.fraction(at: CGPoint(x: 5, y: 720), side: .left), "not touching")
        XCTAssertNil(layout.fraction(at: CGPoint(x: 0, y: 5), side: .left), "corner")
        XCTAssertNil(layout.fraction(at: CGPoint(x: 0, y: 720), side: .right))
        XCTAssertNil(layout.fraction(at: CGPoint(x: 2559, y: 720), side: .right), "leads to the second screen")
        XCTAssertNotNil(layout.fraction(at: CGPoint(x: 2559.9, y: 100), side: .right), "nothing beyond above the second screen")
        XCTAssertNil(layout.fraction(at: CGPoint(x: 2560, y: 650), side: .left), "leads back to the main screen")
        XCTAssertEqual(try XCTUnwrap(layout.fraction(at: CGPoint(x: 3999.9, y: 650), side: .right)), 0.5, accuracy: 0.001)
        XCTAssertNotNil(layout.fraction(at: CGPoint(x: 1000, y: 0), side: .above))
        XCTAssertNotNil(layout.fraction(at: CGPoint(x: 1000, y: 1439.9), side: .below))
    }

    func testReturnPointDoesNotTouchTheEdge() {
        for side in ScreenSide.allCases {
            let p = layout.point(at: 0.5, side: side, near: CGPoint(x: 100, y: 100))
            XCTAssertTrue(layout.screens[0].contains(p))
            XCTAssertNil(layout.fraction(at: p, side: side))
        }
    }

    func testPushNeedsDistanceWithoutPause() {
        var push = EdgePush(distance: 80)
        XCTAssertFalse(push.add(50, at: 0))
        XCTAssertFalse(push.add(50, at: 1), "a pause starts over")
        XCTAssertFalse(push.add(-40, at: 1.1))
        XCTAssertFalse(push.add(60, at: 1.2))
        XCTAssertTrue(push.add(20, at: 1.3))
    }

    func testPointerCrossesAndReturns() {
        for side in ScreenSide.allCases {
            var p = RemotePointer(size: (1920, 1080), side: side, fraction: 0.25)
            XCTAssertEqual(p.fraction, 0.25, accuracy: 0.001)
            let into: (Double, Double) = switch side { case .left: (-300, 0); case .right: (300, 0); case .above: (0, -300); case .below: (0, 300) }
            XCTAssertFalse(p.move(dx: into.0, dy: into.1, at: 0, canLeave: true))
            XCTAssertEqual(p.fraction, 0.25, accuracy: 0.001)
            XCTAssertFalse(p.move(dx: -into.0, dy: -into.1, at: 0.1, canLeave: true), "just back at the edge")
            XCTAssertFalse(p.move(dx: -into.0, dy: -into.1, at: 0.2, canLeave: false), "dragging")
            XCTAssertTrue(p.move(dx: -into.0, dy: -into.1, at: 0.3, canLeave: true))
        }
        var p = RemotePointer(size: (1920, 1080), side: .left, fraction: 0.5)
        XCTAssertFalse(p.move(dx: -9999, dy: -9999, at: 0, canLeave: true), "far edges only stop the pointer")
        XCTAssertEqual(p.point, RemotePoint(x: 0, y: 0))
    }

    func testControlSize() throws {
        func status(_ extra: String) throws -> HostStatus {
            try JSONDecoder().decode(HostStatus.self, from: Data("""
            {"name":"PC","displays":[{"id":"a","name":"a","pixelWidth":3840,"pixelHeight":2160,"width":2560,"height":1440,"primary":true}]\(extra)}
            """.utf8))
        }
        XCTAssertEqual(try status("").controlSize.width, 2560, accuracy: 0.1)
        let whole = try status(",\"inputOnly\":true,\"desktopPixelWidth\":5760,\"desktopPixelHeight\":2160").controlSize
        XCTAssertEqual(whole.width, 3840, accuracy: 0.1)
        XCTAssertEqual(whole.height, 1440, accuracy: 0.1)
    }
}
