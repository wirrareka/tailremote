// The prebuilt macOS WebRTC framework contains support for custom audio devices but ships its header only
// for iOS. These declarations mirror RTCAudioDevice.h of the same release (M158); check them when upgrading.
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

@class RTCPeerConnectionFactory;
@protocol RTCVideoDecoderFactory;

NS_ASSUME_NONNULL_BEGIN

typedef OSStatus (^RTCAudioDeviceGetPlayoutDataBlock)(AudioUnitRenderActionFlags *actionFlags, const AudioTimeStamp *timestamp,
                                                      NSInteger inputBusNumber, UInt32 frameCount, AudioBufferList *outputData);

@protocol RTCAudioDeviceDelegate <NSObject>
@property(readonly) double preferredOutputSampleRate;
@property(readonly) NSTimeInterval preferredOutputIOBufferDuration;
@property(readonly, nonnull) RTCAudioDeviceGetPlayoutDataBlock getPlayoutData;
- (void)notifyAudioOutputParametersChange;
- (void)notifyAudioOutputInterrupted;
- (void)dispatchAsync:(dispatch_block_t)block;
- (void)dispatchSync:(dispatch_block_t)block;
@end

@protocol RTCAudioDevice <NSObject>
@property(readonly) double deviceInputSampleRate;
@property(readonly) NSTimeInterval inputIOBufferDuration;
@property(readonly) NSInteger inputNumberOfChannels;
@property(readonly) NSTimeInterval inputLatency;
@property(readonly) double deviceOutputSampleRate;
@property(readonly) NSTimeInterval outputIOBufferDuration;
@property(readonly) NSInteger outputNumberOfChannels;
@property(readonly) NSTimeInterval outputLatency;
@property(readonly) BOOL isInitialized;
- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate;
- (BOOL)terminateDevice;
@property(readonly) BOOL isPlayoutInitialized;
- (BOOL)initializePlayout;
@property(readonly) BOOL isPlaying;
- (BOOL)startPlayout;
- (BOOL)stopPlayout;
@property(readonly) BOOL isRecordingInitialized;
- (BOOL)initializeRecording;
@property(readonly) BOOL isRecording;
- (BOOL)startRecording;
- (BOOL)stopRecording;
@end

/// Creates a factory (an RTCPeerConnectionFactory) that plays audio through `device`.
id TRMakePeerConnectionFactory(id decoderFactory, id<RTCAudioDevice> device);

NS_ASSUME_NONNULL_END
