import AudioToolbox
import CoreAudio
import Foundation
import WebRTCAudioDevice

struct AudioOutputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String

    static func all() -> [AudioOutputDevice] {
        var address = property(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streams = property(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr, streamSize > 0,
                  number(id, kAudioDevicePropertyIsHidden) != 1,
                  let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioOutputDevice(id: id, uid: uid, name: name)
        }
    }

    static func property(_ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = property(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = property(selector), value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

/// Plays remote audio on the device chosen in the menu, or on the system's output.
///
/// WebRTC calls it on its own audio thread; `delegate.dispatchAsync` brings device changes there too.
final class AudioOutput: NSObject, RTCAudioDevice {
    static let shared = AudioOutput()

    private var delegate: RTCAudioDeviceDelegate?
    private var unit: AudioUnit?
    private var render: RTCAudioDeviceGetPlayoutDataBlock?
    /// The device in use; nil while following the system output.
    private(set) var currentDevice: AudioDeviceID?
    private(set) var isPlaying = false
    private(set) var isPlayoutInitialized = false

    private override init() {
        super.init()
        // Falls back to the system output when the chosen device is unplugged, and returns when it is back.
        var address = AudioOutputDevice.property(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            self?.applySelection()
        }
    }

    /// Switches a running stream to the device in Settings without reconnecting.
    func applySelection() {
        guard let delegate else { return }
        delegate.dispatchAsync { [self] in
            guard isPlayoutInitialized, Self.selectedDevice() != currentDevice else { return }
            let wasPlaying = isPlaying
            disposeUnit()
            delegate.notifyAudioOutputInterrupted()
            isPlayoutInitialized = makeUnit()
            if wasPlaying { _ = startPlayout() }
        }
    }

    private static func selectedDevice() -> AudioDeviceID? {
        guard let uid = Settings.audioOutput?.uid else { return nil }
        return AudioOutputDevice.all().first { $0.uid == uid }?.id
    }

    private func makeUnit() -> Bool {
        let device = Self.selectedDevice()
        if makeUnit(device) { return true }
        Log.write("audio output unavailable, using the system output")
        return device != nil && makeUnit(nil)
    }

    private func makeUnit(_ device: AudioDeviceID?) -> Bool {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: device == nil ? kAudioUnitSubType_DefaultOutput : kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return false }
        AudioComponentInstanceNew(component, &unit)
        guard let unit else { return false }

        // The unit converts from WebRTC's 48 kHz stereo to whatever the device runs at.
        var format = AudioStreamBasicDescription(
            mSampleRate: deviceOutputSampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var callback = AURenderCallbackStruct(inputProc: { context, flags, time, bus, frames, data in
            guard let data else { return noErr }
            let output = Unmanaged<AudioOutput>.fromOpaque(context).takeUnretainedValue()
            return output.render?(flags, time, Int(bus), frames, data) ?? noErr
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        var status = noErr
        if var id = device {
            status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout.size(ofValue: id)))
        }
        if status == noErr {
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, UInt32(MemoryLayout.size(ofValue: format)))
        }
        if status == noErr {
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, UInt32(MemoryLayout.size(ofValue: callback)))
        }
        if status == noErr { status = AudioUnitInitialize(unit) }
        guard status == noErr else {
            Log.write("audio output failed, status \(status)")
            disposeUnit()
            return false
        }
        currentDevice = device
        return true
    }

    private func disposeUnit() {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
        currentDevice = nil
        isPlaying = false
        isPlayoutInitialized = false
    }

    // MARK: RTCAudioDevice

    let deviceOutputSampleRate = 48_000.0
    let outputIOBufferDuration = 0.01
    let outputNumberOfChannels = 2
    let outputLatency = 0.0
    private(set) var isInitialized = false

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        self.delegate = delegate
        render = delegate.getPlayoutData
        isInitialized = true
        return true
    }

    func terminateDevice() -> Bool {
        disposeUnit()
        delegate = nil
        render = nil
        isInitialized = false
        return true
    }

    func initializePlayout() -> Bool {
        if !isPlayoutInitialized { isPlayoutInitialized = makeUnit() }
        return isPlayoutInitialized
    }

    func startPlayout() -> Bool {
        guard let unit, AudioOutputUnitStart(unit) == noErr else { return false }
        isPlaying = true
        return true
    }

    func stopPlayout() -> Bool {
        disposeUnit()
        return true
    }

    // The viewer never records.
    let deviceInputSampleRate = 48_000.0
    let inputIOBufferDuration = 0.01
    let inputNumberOfChannels = 1
    let inputLatency = 0.0
    let isRecordingInitialized = false
    let isRecording = false
    func initializeRecording() -> Bool { false }
    func startRecording() -> Bool { false }
    func stopRecording() -> Bool { true }
}
