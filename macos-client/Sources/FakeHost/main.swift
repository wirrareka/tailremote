// A test host: streams a moving test pattern through the real TailRTC engine and logs the input it
// receives. Lets the viewer be exercised end to end without Screen Recording permission.
//
//   swift run FakeHost [port] [H265|H264] [width] [height] [fps]        access code: TEST42
import CTailRTC
import CoreMedia
import Foundation
import Network
import VideoToolbox

setvbuf(stdout, nil, _IOLBF, 0)
let arg = { (i: Int, d: String) in CommandLine.arguments.count > i ? CommandLine.arguments[i] : d }
let port = UInt16(arg(1, "7999"))!
var codec = arg(2, "H265")
let width = Int(arg(3, "1920"))!, height = Int(arg(4, "1080"))!, fps = Int(arg(5, "60"))!
let passcode = "TEST42"
/// Environment: NOISY=1 streams hard-to-encode content, BITRATE sets the target in Mbps.
let environment = ProcessInfo.processInfo.environment
let noisy = environment["NOISY"] != nil, bitrate = Int(environment["BITRATE"] ?? "15")! * 1_000_000
/// LOSS drops that percentage of outgoing packets; SKIP=n withholds every nth encoded frame.
let loss = Double(environment["LOSS"] ?? "0")! / 100, skip = Int(environment["SKIP"] ?? "0")!
/// AUDIOGAP=n plays n seconds of audio, then pauses for n, like a desktop where sound comes and goes.
let audioGap = Double(environment["AUDIOGAP"] ?? "0")!
/// NOKEY=1 ignores keyframe requests once streaming, like an encoder that cannot force one.
let ignoresKeyframeRequests = environment["NOKEY"] != nil
/// MUTEVIDEO=n stops sending video after n frames of each session while the connection stays up.
let muteAfter = Int(environment["MUTEVIDEO"] ?? "0")!
/// OLDHOST=1 behaves like a host without input-only sessions.
let isOldHost = environment["OLDHOST"] != nil
let noise = (0..<65536).map { _ in UInt8.random(in: 16...235) }

private let realSendto = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -1), "sendto"), // RTLD_NEXT
    to: (@convention(c) (Int32, UnsafeRawPointer?, Int, Int32, UnsafeRawPointer?, socklen_t) -> Int).self)
nonisolated(unsafe) var droppedPackets = 0

/// Replaces libc's sendto for the statically linked engine, to simulate a lossy network.
@_cdecl("sendto")
func lossySendto(_ fd: Int32, _ data: UnsafeRawPointer?, _ count: Int, _ flags: Int32, _ to: UnsafeRawPointer?, _ length: socklen_t) -> Int {
    if loss > 0, count > 200, Double.random(in: 0..<1) < loss { droppedPackets += 1; return count }
    return realSendto(fd, data, count, flags, to, length)
}

final class Stream {
    var rtc: OpaquePointer?
    var encoder: VTCompressionSession?
    var timer: DispatchSourceTimer?
    var pool: CVPixelBufferPool?
    var frame = 0
    var encoded = 0
    var audioTimer: DispatchSourceTimer?
    var wantKeyframe = true
    let queue = DispatchQueue(label: "encode", qos: .userInteractive)

    func answer(_ offer: String, ip: String, inputOnly: Bool) -> String? {
        var c = tailrtc_config_t()
        c.user_data = Unmanaged.passUnretained(self).toOpaque()
        c.max_bitrate_bps = UInt32(max(40_000_000, bitrate * 2))
        c.on_connected = { _ in print("event connected") }
        c.on_disconnected = { _ in print("event disconnected") }
        c.on_request_keyframe = { p in
            let s = Unmanaged<Stream>.fromOpaque(p!).takeUnretainedValue()
            print("event keyframe requested, dropped packets", droppedPackets)
            s.queue.async { if !ignoresKeyframeRequests || s.frame < 120 { s.wantKeyframe = true } }
        }
        c.on_datachannel_open = { p, label in
            print("event channel", String(cString: label!))
            let s = Unmanaged<Stream>.fromOpaque(p!).takeUnretainedValue()
            for m: [UInt8] in [[0x11, 4] + Array("text".utf8)] { tailrtc_send_datachannel_binary(s.rtc, m, m.count) }
        }
        c.on_datachannel_message = { _, data, len in
            let bytes = UnsafeBufferPointer(start: data, count: len)
            print("input", bytes.first.map { $0 < 0x20 } == true
                  ? bytes.map { String(format: "%02x", $0) }.joined() : String(decoding: bytes, as: UTF8.self))
        }
        rtc = tailrtc_create(&c)
        tailrtc_set_preferred_codec(rtc, codec)
        var buf = [CChar](repeating: 0, count: 65536)
        let ok = ip.withCString { p -> Int32 in
            var ips: [UnsafePointer<CChar>?] = [p]
            return tailrtc_handle_offer(rtc, offer, &ips, 1, &buf, buf.count)
        }
        guard ok == 0 else { print("offer rejected", ok); return nil }
        if !inputOnly { startEncoder() }
        return String(cString: buf)
    }

    func startEncoder() {
        print("event video started")
        VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == "H265" ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &encoder)
        for (k, v) in [(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as CFTypeRef), (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
                       (kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber), (kVTCompressionPropertyKey_MaxKeyFrameInterval, (codec == "H265" ? 7200 : fps * 4) as CFNumber)] {
            VTSessionSetProperty(encoder!, key: k, value: v)
        }
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pool)
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .microseconds(200))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        // Silent 20 ms stereo Opus packets: enough to prove audio is negotiated, decoded and played.
        let silence: [UInt8] = [0xFC, 0xFF, 0xFE]
        var timestamp: UInt32 = 0
        let a = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        a.schedule(deadline: .now(), repeating: 0.02)
        a.setEventHandler { [weak self] in
            guard let self else { return }
            timestamp &+= 960
            if audioGap > 0, Int(Double(timestamp) / 48000 / audioGap) % 2 == 0 { return }
            tailrtc_send_audio_packet(self.rtc, silence, silence.count, timestamp)
        }
        a.resume()
        audioTimer = a
    }

    func tick() {
        var stats = tailrtc_stats_t()
        tailrtc_get_stats(rtc, &stats)
        guard stats.connected != 0 else { return }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &out)
        guard let pb = out else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let bar = (frame * 8) % (width - 80)
        for r in 0..<height {
            memset(y + r * stride, Int32(40 + r * 150 / height), width)
            memset(y + r * stride + bar, 235, 80)
        }
        if noisy {
            // Blocks of moving noise in most of the frame cost as many bits as a busy video.
            for r in Swift.stride(from: 0, to: height * 3 / 4, by: 2) {
                let offset = Int.random(in: 0..<(noise.count - width))
                noise.withUnsafeBytes { memcpy(y + r * stride, $0.baseAddress! + offset, width); memcpy(y + (r + 1) * stride, $0.baseAddress! + offset, width) }
            }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, 110, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * height / 2)
        CVPixelBufferUnlockBaseAddress(pb, [])
        frame += 1
        let key = wantKeyframe
        wantKeyframe = false
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        VTCompressionSessionEncodeFrame(encoder!, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil, infoFlagsOut: nil) { [weak self] _, _, sample in
            if let sample { self?.send(sample, pts) }
        }
    }

    func send(_ sample: CMSampleBuffer, _ pts: CMTime) {
        encoded += 1
        if skip > 0, encoded > 120, encoded % skip == 0 { return }
        if muteAfter > 0, encoded > muteAfter { return }
        guard let rtc, let block = sample.dataBuffer, let bytes = try? block.dataBytes(), let format = sample.formatDescription else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let hevc = codec == "H265"
        let sets: [[UInt8]] = !isKey ? [] : (0..<(hevc ? 3 : 2)).map { i in
            var p: UnsafePointer<UInt8>?, n = 0
            if hevc { CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
            else { CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
            return Array(UnsafeBufferPointer(start: p, count: n))
        }
        let vps = hevc ? sets.first ?? [] : [], sps = sets.dropFirst(hevc ? 1 : 0).first ?? [], pps = sets.last ?? []
        bytes.withUnsafeBytes { d in vps.withUnsafeBufferPointer { v in sps.withUnsafeBufferPointer { s in pps.withUnsafeBufferPointer { p in
            var f = tailrtc_video_frame_t()
            f.codec = hevc ? TAILRTC_CODEC_H265 : TAILRTC_CODEC_H264
            f.data = d.bindMemory(to: UInt8.self).baseAddress
            f.len = d.count
            f.is_avcc = 1
            f.rtp_timestamp_90khz = UInt32(truncatingIfNeeded: CMTimeConvertScale(pts, timescale: 90000, method: .default).value)
            f.is_keyframe = isKey ? 1 : 0
            f.vps = v.baseAddress; f.vps_len = v.count
            f.sps = s.baseAddress; f.sps_len = s.count
            f.pps = p.baseAddress; f.pps_len = p.count
            _ = tailrtc_send_video_frame_ex(rtc, &f)
        }}}}
    }

    func stop() {
        timer?.cancel()
        audioTimer?.cancel()
        queue.sync {}
        if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(encoder) }
        tailrtc_destroy(rtc)
        rtc = nil
    }
}

/// The address other machines would use. Offering 127.0.0.1 misleads ICE: replies to the viewer's
/// sockets leave from their interface's address, so the viewer ignores them.
func primaryAddress() -> String {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(9).bigEndian
    address.sin_addr.s_addr = inet_addr("192.0.2.1") // Connecting a UDP socket only picks a route; nothing is sent.
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
    }
    return ok ? String(cString: inet_ntoa(address.sin_addr)) : "127.0.0.1"
}

var stream: Stream?

func respond(_ method: String, _ path: String, _ headers: [String: String], _ body: Data) -> (Int, [String: Any], [String: String]) {
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    print("http", method, path, path == "/api/offer" ? json.filter { $0.key != "sdp" } : json)
    if method != "GET", headers["origin"] != "http://" + (headers["host"] ?? "") { return (403, ["error": "Bad origin"], [:]) }
    if path == "/api/auth" {
        return json["token"] as? String == passcode ? (200, ["ok": true], ["Set-Cookie": "tr_direct=\(passcode); HttpOnly; Path=/"])
            : (401, ["error": "Incorrect passcode.", "authRequired": true], [:])
    }
    guard headers["cookie"]?.contains("tr_direct=\(passcode)") == true else { return (401, ["error": "Authentication required.", "authRequired": true], [:]) }
    switch (method, path) {
    case ("GET", "/api/status"):
        return (200, ["name": "Fake Host", "platform": "macos", "relativeMouse": !isOldHost, "inputOnly": !isOldHost, "codecs": ["H264", "H265"], "displays": [
            ["id": "a", "name": "Test Pattern", "pixelWidth": width, "pixelHeight": height, "primary": true, "isVirtual": false]]], [:])
    case ("POST", "/api/offer"):
        stream?.stop()
        if json["preferredCodec"] as? String == "H264" { codec = "H264" }
        let s = Stream()
        stream = s
        guard let sdp = s.answer(json["sdp"] as? String ?? "", ip: primaryAddress(), inputOnly: !isOldHost && json["inputOnly"] as? Bool == true) else { return (500, ["error": "offer failed"], [:]) }
        return (200, ["sessionID": "s1", "sdp": sdp], [:])
    case ("DELETE", _):
        stream?.stop(); stream = nil
        return (200, [:], [:])
    default: return (200, [:], [:])
    }
}

func serve(_ c: NWConnection, _ buffer: Data = Data()) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, done, _ in
        let buffer = buffer + (data ?? Data())
        if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
            let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var headers: [String: String] = [:]
            for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
            let body = buffer[end.upperBound...]
            if body.count >= Int(headers["content-length"] ?? "0")! {
                let first = lines[0].split(separator: " ").map(String.init)
                let (status, json, extra) = respond(first[0], first[1], headers, Data(body))
                let payload = try! JSONSerialization.data(withJSONObject: json)
                var head = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n"
                for (k, v) in extra { head += "\(k): \(v)\r\n" }
                c.send(content: Data((head + "\r\n").utf8) + payload, completion: .contentProcessed { _ in c.cancel() })
                return
            }
        }
        if done { c.cancel() } else { serve(c, buffer) }
    }
}

let parameters = NWParameters.tcp
parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
let listener = try NWListener(using: parameters)
listener.newConnectionHandler = { $0.start(queue: .main); serve($0) }
listener.start(queue: .main)
print("FakeHost http://127.0.0.1:\(port)/t/\(passcode) \(codec) \(width)x\(height)@\(fps)")
dispatchMain()
