// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc): see AntennaVideoEncoder.h.
#import "AntennaVideoEncoder.h"

/// The SDK's H.264 encoder with other quality-scaler thresholds; every other call goes to it unchanged.
@interface AntennaThresholdEncoder : NSObject <RTCVideoEncoder>
- (instancetype)initWithEncoder:(id<RTCVideoEncoder>)inner;
@end

@implementation AntennaThresholdEncoder {
  id<RTCVideoEncoder> _inner;
  BOOL _screen;
}

- (instancetype)initWithEncoder:(id<RTCVideoEncoder>)inner {
  if (self = [super init]) _inner = inner;
  return self;
}

- (void)setCallback:(nullable RTCVideoEncoderCallback)callback {
  [_inner setCallback:callback];
}

- (NSInteger)startEncodeWithSettings:(RTCVideoEncoderSettings*)settings numberOfCores:(int)numberOfCores {
  _screen = settings.mode == RTCVideoCodecModeScreensharing;
  return [_inner startEncodeWithSettings:settings numberOfCores:numberOfCores];
}

- (NSInteger)releaseEncoder {
  return [_inner releaseEncoder];
}

- (NSInteger)encode:(RTCVideoFrame*)frame
    codecSpecificInfo:(nullable id<RTCCodecSpecificInfo>)info
           frameTypes:(NSArray<NSNumber*>*)frameTypes {
  return [_inner encode:frame codecSpecificInfo:info frameTypes:frameTypes];
}

- (int)setBitrate:(uint32_t)bitrateKbit framerate:(uint32_t)framerate {
  return [_inner setBitrate:bitrateKbit framerate:framerate];
}

- (NSString*)implementationName {
  return [_inner implementationName];
}

- (nullable RTCVideoEncoderQpThresholds*)scalingSettings {
  if (_screen) return [_inner scalingSettings];
  return [[RTCVideoEncoderQpThresholds alloc] initWithThresholdsLow:[AntennaVideoEncoderFactory h264Low]
                                                               high:[AntennaVideoEncoderFactory h264High]];
}

- (NSInteger)resolutionAlignment {
  return _inner.resolutionAlignment;
}

- (BOOL)applyAlignmentToAllSimulcastLayers {
  return _inner.applyAlignmentToAllSimulcastLayers;
}

- (BOOL)supportsNativeHandle {
  return _inner.supportsNativeHandle;
}

@end

@implementation AntennaVideoEncoderFactory {
  id<RTCVideoEncoderFactory> _inner;
}

+ (int)h264Low {
  return 24;
}

+ (int)h264High {
  return 33;
}

- (instancetype)initWithFactory:(id<RTCVideoEncoderFactory>)inner {
  if (self = [super init]) _inner = inner;
  return self;
}

- (nullable id<RTCVideoEncoder>)createEncoder:(RTCVideoCodecInfo*)info {
  id<RTCVideoEncoder> encoder = [_inner createEncoder:info];
  if (![encoder isKindOfClass:[RTCVideoEncoderH264 class]]) return encoder;
  return [[AntennaThresholdEncoder alloc] initWithEncoder:encoder];
}

- (NSArray<RTCVideoCodecInfo*>*)supportedCodecs {
  return [_inner supportedCodecs];
}

// The protocol's optional members (implementations, encoderSelector, codec support queries) go to the inner factory.
- (BOOL)respondsToSelector:(SEL)selector {
  return [super respondsToSelector:selector] || [_inner respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector {
  return [_inner respondsToSelector:selector] ? _inner : nil;
}

@end
