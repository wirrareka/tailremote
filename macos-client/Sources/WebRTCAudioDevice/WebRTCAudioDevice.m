#import "WebRTCAudioDevice.h"
#import <WebRTC/WebRTC.h>

id TRMakePeerConnectionFactory(id decoderFactory, id<RTCAudioDevice> device) {
    return [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:nil decoderFactory:decoderFactory audioDevice:device];
}
