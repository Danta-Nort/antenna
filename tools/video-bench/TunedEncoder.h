// SPDX-License-Identifier: AGPL-3.0-only
// The bench's "call" arm (bench.m): the WebRTC SDK's VideoToolbox encoders with other quality-scaler thresholds and a
// cap on each frame's QP. Every frame is still encoded by the SDK's encoder. Tried for the app on 2026-12-01 and not
// shipped: on the bench it was within run-to-run noise of the SDK's own settings (docs/research/facetime-video.md).
// Kept to measure the next idea against.
#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

NS_ASSUME_NONNULL_BEGIN

/// The numbers the call encoders use. QP is the quantizer on the shared H.264/HEVC 0–51 scale: higher is coarser.
@interface BenchTuning : NSObject

/// libwebrtc's quality scaler lowers the resolution while the average QP stays above `high` and raises it again
/// below `low` (the SDK's own values are 28/39 for both codecs).
@property(nonatomic) int h264Low;
@property(nonatomic) int h264High;
@property(nonatomic) int hevcLow;
@property(nonatomic) int hevcHigh;

/// kVTCompressionPropertyKey_MaxAllowedFrameQP for camera video: no frame is coarser than this; when the bitrate
/// budget runs out at the cap, VideoToolbox drops a frame instead. 0 leaves the encoder uncapped. Kept above the
/// scaler's `high`, so a capped stream still reads as "too coarse" and the resolution steps down. Calls cap H.264
/// only: it runs in VideoToolbox's low-latency mode, the mode the cap is made for.
@property(nonatomic) int h264MaxQp;
@property(nonatomic) int hevcMaxQp;

/// HEVC only (the SDK sets no data rate limit for it, so VideoToolbox may overshoot the target for seconds): the
/// most bytes one window may carry, as a multiple of the target bitrate, and the window, seconds. 0 leaves it unset.
@property(nonatomic) double hevcPeakFactor;
@property(nonatomic) double hevcPeakWindow;

/// H.264: the same limit in place of the SDK's (10 × the target per second, the target over 5 s). 0 keeps the SDK's.
@property(nonatomic) double h264PeakFactor;
@property(nonatomic) double h264PeakWindow;

/// The tuning the bench measured as "call".
+ (instancetype)callDefaults;

/// The SDK's behaviour unchanged (the SDK's 28/39 thresholds, no cap, no limit): for comparison runs.
+ (instancetype)sdkDefaults;

@end

/// Wraps an encoder factory: H.264 and HEVC encoders come back wrapped with [BenchTuning]; every other codec,
/// and screen sharing, as the inner factory made them.
@interface BenchTunedEncoderFactory : NSObject <RTCVideoEncoderFactory>

- (instancetype)initWithFactory:(id<RTCVideoEncoderFactory>)inner tuning:(BenchTuning*)tuning;

@end

NS_ASSUME_NONNULL_END
