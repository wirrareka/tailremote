import Foundation
import TailRemoteKit
import WebRTC

struct StreamStatistics: Equatable {
    var codec = "?"
    var width = 0
    var height = 0
    var fps = 0.0
    var received = 0
    var decoded = 0
    var keyframes = 0
    var keyframeRequests = 0
    var nacks = 0
    var dropped = 0
    var bytes = 0
    var packetsLost = 0
    var rttMs = 0.0
    /// Averages over the whole session.
    var decodeMs = 0.0
    var jitterBufferMs = 0.0
    var audioSamples = 0
}

/// Forwards decoded frames without touching the main thread.
final class FrameRenderer: NSObject, RTCVideoRenderer {
    var onFrame: ((RTCVideoFrame) -> Void)?
    var onFirstFrame: (() -> Void)?

    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        onFrame?(frame)
        if let first = onFirstFrame {
            onFirstFrame = nil
            first()
        }
    }
}

/// A single RTCPeerConnection and its DataChannels. Never reused across reconnects.
final class Peer: NSObject {
    enum Event { case connected, inputReady, lost, drained, message(HostMessage) }

    let renderer = FrameRenderer()
    let sender: InputSender
    var onEvent: ((Event) -> Void)?

    private let pc: RTCPeerConnection
    private let reliable: RTCDataChannel
    private let lossy: RTCDataChannel
    private let videoTrack: RTCVideoTrack?
    private var disconnectTimer: DispatchWorkItem?

    init(factory: RTCPeerConnectionFactory, audio: Bool) {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.tcpCandidatePolicy = .disabled
        config.iceServers = []
        pc = factory.peerConnection(with: config, constraints: Self.noConstraints, delegate: nil)!

        reliable = pc.dataChannel(forLabel: "input", configuration: RTCDataChannelConfiguration())!
        let lossyConfig = RTCDataChannelConfiguration()
        lossyConfig.isOrdered = false
        lossyConfig.maxRetransmits = 0
        lossy = pc.dataChannel(forLabel: "mouse", configuration: lossyConfig)!
        sender = InputSender(reliable: reliable, lossy: lossy)

        let receiveOnly = RTCRtpTransceiverInit()
        receiveOnly.direction = .recvOnly
        let video = pc.addTransceiver(of: .video, init: receiveOnly)
        if audio { pc.addTransceiver(of: .audio, init: receiveOnly) }
        videoTrack = video?.receiver.track as? RTCVideoTrack
        super.init()

        videoTrack?.add(renderer)
        pc.delegate = self
        reliable.delegate = self
        lossy.delegate = self
    }

    private static let noConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    func makeOffer() async throws -> String {
        let offer = try await pc.offer(for: Self.noConstraints)
        let sdp = SDP.requestingStereo(offer.sdp)
        try await pc.setLocalDescription(RTCSessionDescription(type: .offer, sdp: sdp))
        return sdp
    }

    func accept(answer: String) async throws {
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
    }

    func sendText(_ text: String) {
        guard reliable.readyState == .open else { return }
        reliable.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false))
    }

    func close() {
        onEvent = nil
        renderer.onFrame = nil
        renderer.onFirstFrame = nil
        disconnectTimer?.cancel()
        videoTrack?.remove(renderer)
        reliable.delegate = nil
        lossy.delegate = nil
        pc.delegate = nil
        pc.close()
    }

    func statistics() async -> StreamStatistics {
        let report = await withCheckedContinuation { done in pc.statistics { done.resume(returning: $0) } }
        var out = StreamStatistics()
        func number(_ s: RTCStatistics, _ key: String) -> Double { (s.values[key] as? NSNumber)?.doubleValue ?? 0 }
        for s in report.statistics.values {
            if s.type == "inbound-rtp", s.values["kind"] as? String == "video" {
                let id = s.values["codecId"] as? String ?? ""
                out.codec = (report.statistics[id]?.values["mimeType"] as? String)?.replacingOccurrences(of: "video/", with: "") ?? "?"
                out.width = Int(number(s, "frameWidth"))
                out.height = Int(number(s, "frameHeight"))
                out.fps = number(s, "framesPerSecond")
                out.received = Int(number(s, "framesReceived"))
                out.decoded = Int(number(s, "framesDecoded"))
                out.keyframes = Int(number(s, "keyFramesDecoded"))
                out.keyframeRequests = Int(number(s, "pliCount"))
                out.nacks = Int(number(s, "nackCount"))
                out.dropped = Int(number(s, "framesDropped"))
                out.bytes = Int(number(s, "bytesReceived"))
                out.packetsLost = Int(number(s, "packetsLost"))
                out.decodeMs = number(s, "totalDecodeTime") / max(1, number(s, "framesDecoded")) * 1000
                out.jitterBufferMs = number(s, "jitterBufferDelay") / max(1, number(s, "jitterBufferEmittedCount")) * 1000
            } else if s.type == "inbound-rtp", s.values["kind"] as? String == "audio" {
                out.audioSamples = Int(number(s, "totalSamplesReceived"))
            } else if s.type == "candidate-pair", (s.values["nominated"] as? NSNumber)?.boolValue == true {
                out.rttMs = number(s, "currentRoundTripTime") * 1000
            }
        }
        return out
    }
}

extension Peer: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        DispatchQueue.main.async { [self] in
            disconnectTimer?.cancel()
            switch newState {
            case .connected: onEvent?(.connected)
            case .failed: onEvent?(.lost)
            case .disconnected:
                // Brief network changes recover on their own.
                let item = DispatchWorkItem { [weak self] in self?.onEvent?(.lost) }
                disconnectTimer = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
            default: break
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

extension Peer: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.label == "input", dataChannel.readyState == .open {
            DispatchQueue.main.async { [weak self] in self?.onEvent?(.inputReady) }
        }
        // Input is useless without the reliable channel even if video still flows.
        if dataChannel.label == "input", dataChannel.readyState == .closed {
            DispatchQueue.main.async { [weak self] in self?.onEvent?(.lost) }
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let message = buffer.isBinary
            ? HostMessage(binary: buffer.data)
            : HostMessage(text: String(decoding: buffer.data, as: UTF8.self))
        guard let message else { return }
        DispatchQueue.main.async { [weak self] in self?.onEvent?(.message(message)) }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didChangeBufferedAmount amount: UInt64) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(.drained) }
    }
}
