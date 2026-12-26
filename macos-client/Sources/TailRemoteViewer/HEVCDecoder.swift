import CoreMedia
import TailRemoteKit
import VideoToolbox
import WebRTC

/// Hardware HEVC decoder. The prebuilt WebRTC framework can depacketize H265 but ships no decoder.
final class HEVCDecoder: NSObject, RTCVideoDecoder {
    private static let ok = 0
    private static let error = -1 // WEBRTC_VIDEO_CODEC_ERROR: libwebrtc answers with a keyframe request.

    private var callback: RTCVideoDecoderCallback?
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var failures = FailureCount()

    /// Posted when a frame could not be decoded and a fresh keyframe would clean up the picture.
    static let needsKeyframe = Notification.Name("HEVCDecoderNeedsKeyframe")
    private static let failureLimit = 3

    /// Frames in a row that VideoToolbox rejected. A new session gets a new count, so late callbacks
    /// from an old one cannot affect it.
    private final class FailureCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func reset() { lock.withLock { count = 0 } }
        func increment() -> Int { lock.withLock { count += 1; return count } }
        var value: Int { lock.withLock { count } }
    }

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) { self.callback = callback }
    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int { Self.ok }
    func implementationName() -> String { "VideoToolbox HEVC" }

    func release() -> Int {
        invalidateSession()
        parameterSets = []
        format = nil
        callback = nil
        return Self.ok
    }

    func decode(_ image: RTCEncodedImage, missingFrames: Bool, codecSpecificInfo info: RTCCodecSpecificInfo?, renderTimeMs: Int64) -> Int {
        let unit = HEVC.parse(image.buffer)
        if let sets = unit.parameterSets, sets != parameterSets || format == nil {
            guard let newFormat = Self.makeFormat(sets) else { return Self.error }
            if let session, !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: newFormat) {
                invalidateSession()
            }
            parameterSets = sets
            format = newFormat
        }
        // Returning an error makes libwebrtc discard everything until the next keyframe, so a single bad frame
        // is only skipped. Several in a row mean a reference is missing and nothing decodes without a keyframe.
        if failures.value >= Self.failureLimit {
            invalidateSession()
            if !unit.isKeyframe { return Self.error }
        }
        guard let format, !unit.payload.isEmpty else { return Self.error }
        if session == nil {
            guard unit.isKeyframe, createSession(format) else { return Self.error }
        }
        guard let session, let sample = Self.makeSample(unit.payload, format: format) else { return Self.error }

        let timestamp = image.timeStamp
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil
        ) { [failures, callback] status, _, pixels, _, _ in
            guard status == noErr, let pixels else {
                if failures.increment() == 1 {
                    Log.write("HEVC frame rejected, status \(status)")
                    NotificationCenter.default.post(name: Self.needsKeyframe, object: nil)
                }
                return
            }
            failures.reset()
            let nowNs = Int64(CACurrentMediaTime() * 1e9)
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0, timeStampNs: nowNs)
            frame.timeStamp = Int32(bitPattern: timestamp)
            callback?(frame)
        }
        if status != noErr {
            Log.write("HEVC decode failed, status \(status)")
            invalidateSession()
            return Self.error
        }
        return Self.ok
    }

    private func invalidateSession() {
        guard let session else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
        self.session = nil
    }

    private func createSession(_ format: CMVideoFormatDescription) -> Bool {
        // No pixel format is requested, so the decoder keeps the stream's native range and bit depth.
        let attributes = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary
        var created: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                           imageBufferAttributes: attributes, outputCallback: nil,
                                           decompressionSessionOut: &created) == noErr, let created else { return false }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        failures = FailureCount()
        return true
    }

    private static func makeFormat(_ sets: [Data]) -> CMVideoFormatDescription? {
        let arrays = sets.map { [UInt8]($0) }
        return arrays[0].withUnsafeBufferPointer { vps in
            arrays[1].withUnsafeBufferPointer { sps in
                arrays[2].withUnsafeBufferPointer { pps in
                    var out: CMFormatDescription?
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil, parameterSetCount: 3,
                        parameterSetPointers: [vps.baseAddress!, sps.baseAddress!, pps.baseAddress!],
                        parameterSetSizes: [vps.count, sps.count, pps.count],
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out)
                    return out
                }
            }
        }
    }

    private static func makeSample(_ payload: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: payload.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: payload.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block,
            payload.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: payload.count) }) == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        var size = payload.count
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                  sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }
}

final class DecoderFactory: NSObject, RTCVideoDecoderFactory {
    /// HEVC level 6.2 and H.264 level 5.2: the host fits its capture size to what the viewer advertises.
    static let hevcLevel = 186

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        func h264(_ profile: String) -> RTCVideoCodecInfo {
            RTCVideoCodecInfo(name: "H264", parameters: [
                "profile-level-id": profile, "packetization-mode": "1", "level-asymmetry-allowed": "1",
            ])
        }
        var codecs = [h264("640c34"), h264("42e034")]
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
            codecs.insert(RTCVideoCodecInfo(name: "H265", parameters: [
                "profile-id": "1", "tier-flag": "0", "level-id": "\(Self.hevcLevel)", "tx-mode": "SRST",
            ]), at: 0)
        }
        return codecs
    }

    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
        info.name == "H265" ? HEVCDecoder() : RTCVideoDecoderH264()
    }
}
