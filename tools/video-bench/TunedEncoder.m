// SPDX-License-Identifier: AGPL-3.0-only
// The bench's tuned encoders: see TunedEncoder.h.
//
// How it reaches the encoder: the SDK's RTCVideoEncoderH264/H265 keep their VideoToolbox session in the instance
// variable `_compressionSession` and create a new one whenever the frame size or pixel format changes. The wrapper
// reads that variable through the Objective-C runtime (checking its name and type, so an SDK that renames it only
// loses the cap, never crashes) and sets its properties on each new session, on the encoder's own queue, before the
// next frame is encoded. The SDK version is the app's, pinned exactly in the plugin's podspec and Package.swift.
#import "TunedEncoder.h"

#import <VideoToolbox/VideoToolbox.h>
#import <objc/runtime.h>
#include <string.h>

@implementation BenchTuning

+ (instancetype)callDefaults {
  BenchTuning* t = [[BenchTuning alloc] init];
  t.h264Low = 24;
  t.h264High = 33;
  t.h264MaxQp = 37;
  t.hevcLow = 26;
  t.hevcHigh = 34;
  // No cap and no limit for HEVC: the SDK runs it without low-latency rate control, and there VideoToolbox meets a
  // cap by overshooting the bitrate rather than dropping frames, so a narrow link queues and loses packets (on the
  // bench: 42 freezes a minute in the dip with the cap, 8 without). BENCH_HEVC / BENCH_HEVC_PEAK set them.
  t.hevcMaxQp = 0;
  t.hevcPeakFactor = 0;
  t.hevcPeakWindow = 0;
  return t;
}

+ (instancetype)sdkDefaults {
  BenchTuning* t = [[BenchTuning alloc] init];
  t.h264Low = 28;
  t.h264High = 39;
  t.hevcLow = 28;
  t.hevcHigh = 39;
  return t;
}

@end

/// The SDK encoder's current VideoToolbox session, or NULL when there is none or the variable is not where expected.
static VTCompressionSessionRef AntennaSessionOf(id encoder) {
  Ivar ivar = class_getInstanceVariable([encoder class], "_compressionSession");
  if (ivar == NULL) return NULL;
  const char* type = ivar_getTypeEncoding(ivar);
  if (type == NULL || strstr(type, "VTCompressionSession") == NULL) return NULL;
  uint8_t* base = (__bridge void*)encoder;
  return *(VTCompressionSessionRef*)(base + ivar_getOffset(ivar));
}

@interface BenchTunedEncoder : NSObject <RTCVideoEncoder>
- (instancetype)initWithEncoder:(id<RTCVideoEncoder>)inner hevc:(BOOL)hevc tuning:(BenchTuning*)tuning;
@end

@implementation BenchTunedEncoder {
  id<RTCVideoEncoder> _inner;
  BOOL _hevc;
  BenchTuning* _tuning;
  BOOL _screen;
  VTCompressionSessionRef _session;  // the session the properties were set on; compared by address only
  uint32_t _targetKbps;
  uint32_t _appliedKbps;  // the target the data rate limit was last set for
}

- (instancetype)initWithEncoder:(id<RTCVideoEncoder>)inner hevc:(BOOL)hevc tuning:(BenchTuning*)tuning {
  if (self = [super init]) {
    _inner = inner;
    _hevc = hevc;
    _tuning = tuning;
  }
  return self;
}

- (int)maxQp {
  return _hevc ? _tuning.hevcMaxQp : _tuning.h264MaxQp;
}

/// Sets the cap (and, for HEVC, the data rate limit) on a session the encoder created since the last call.
- (void)fitSession {
  if (_screen) return;
  VTCompressionSessionRef session = AntennaSessionOf(_inner);
  if (session == NULL || session == _session) return;
  _session = session;
  _appliedKbps = 0;
  OSStatus capStatus = noErr;
  int cap = [self maxQp];
  if (cap > 0) {
    if (@available(iOS 15.0, macOS 12.0, *)) {
      capStatus = VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxAllowedFrameQP,
                                       (__bridge CFTypeRef) @(cap));
    }
  }
  [self fitRateLimit];
  NSLog(@"antenna video: %@ session, max QP %d (%d), scale at QP %d/%d", _hevc ? @"HEVC" : @"H.264", cap,
        (int)capStatus, _hevc ? _tuning.hevcLow : _tuning.h264Low, _hevc ? _tuning.hevcHigh : _tuning.h264High);
}

/// Bytes per window at most the codec's peak factor × the target bitrate. The SDK's H.264 encoder sets its own limit
/// inside encode: whenever the target changes, so this runs again after each encode: until it holds for the target.
- (void)fitRateLimit {
  if (_screen || _session == NULL || _targetKbps == 0 || _appliedKbps == _targetKbps) return;
  double factor = _hevc ? _tuning.hevcPeakFactor : _tuning.h264PeakFactor;
  double window = _hevc ? _tuning.hevcPeakWindow : _tuning.h264PeakWindow;
  if (factor <= 0 || window <= 0) return;
  _appliedKbps = _targetKbps;
  double bytes = _targetKbps * 1000.0 / 8.0 * factor * window;
  NSArray* limits = @[ @((long long)bytes), @(window) ];
  OSStatus status =
      VTSessionSetProperty(_session, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limits);
  if (status != noErr) NSLog(@"antenna video: data rate limit refused (%d)", (int)status);
}

#pragma mark - RTCVideoEncoder

- (void)setCallback:(nullable RTCVideoEncoderCallback)callback {
  [_inner setCallback:callback];
}

- (NSInteger)startEncodeWithSettings:(RTCVideoEncoderSettings*)settings numberOfCores:(int)numberOfCores {
  _screen = settings.mode == RTCVideoCodecModeScreensharing;
  _session = NULL;
  NSInteger result = [_inner startEncodeWithSettings:settings numberOfCores:numberOfCores];
  [self fitSession];
  return result;
}

- (NSInteger)releaseEncoder {
  _session = NULL;
  return [_inner releaseEncoder];
}

- (NSInteger)encode:(RTCVideoFrame*)frame
    codecSpecificInfo:(nullable id<RTCCodecSpecificInfo>)info
           frameTypes:(NSArray<NSNumber*>*)frameTypes {
  // The SDK recreates its session inside encode: when the frame size changes; that frame goes out uncapped, the
  // next ones capped.
  [self fitSession];
  NSInteger result = [_inner encode:frame codecSpecificInfo:info frameTypes:frameTypes];
  [self fitSession];
  [self fitRateLimit];
  return result;
}

- (int)setBitrate:(uint32_t)bitrateKbit framerate:(uint32_t)framerate {
  int result = [_inner setBitrate:bitrateKbit framerate:framerate];
  _targetKbps = bitrateKbit;
  if (_hevc) [self fitRateLimit];  // H.264: after the next encode:, where the SDK sets its own
  return result;
}

- (NSString*)implementationName {
  return [_inner implementationName];
}

- (nullable RTCVideoEncoderQpThresholds*)scalingSettings {
  if (_screen) return [_inner scalingSettings];
  int low = _hevc ? _tuning.hevcLow : _tuning.h264Low;
  int high = _hevc ? _tuning.hevcHigh : _tuning.h264High;
  return [[RTCVideoEncoderQpThresholds alloc] initWithThresholdsLow:low high:high];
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

@implementation BenchTunedEncoderFactory {
  id<RTCVideoEncoderFactory> _inner;
  BenchTuning* _tuning;
}

- (instancetype)initWithFactory:(id<RTCVideoEncoderFactory>)inner tuning:(BenchTuning*)tuning {
  if (self = [super init]) {
    _inner = inner;
    _tuning = tuning;
  }
  return self;
}

- (nullable id<RTCVideoEncoder>)createEncoder:(RTCVideoCodecInfo*)info {
  id<RTCVideoEncoder> encoder = [_inner createEncoder:info];
  if (encoder == nil) return nil;
  BOOL h264 = [encoder isKindOfClass:[RTCVideoEncoderH264 class]];
  Class h265 = NSClassFromString(@"RTCVideoEncoderH265");
  BOOL hevc = h265 != Nil && [encoder isKindOfClass:h265];
  if (!h264 && !hevc) return encoder;
  return [[BenchTunedEncoder alloc] initWithEncoder:encoder hevc:hevc tuning:_tuning];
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
