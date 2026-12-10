// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc), iOS and macOS: the call's H.264 encoders
// report earlier quality-scaler thresholds, so libwebrtc lowers the resolution before frames turn blocky
// (docs/research/facetime-video.md). On an iPhone libwebrtc uses the thresholds the encoder reports, and the SDK's
// 28/39 let a 1080p picture sit at an average QP of 37.7 in a 0.8 Mbit/s dip without ever stepping down (57 % of frames
// above QP 37); with these it steps to about 720p and keeps 11 %. Every frame is still encoded by the SDK's encoder.
#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

NS_ASSUME_NONNULL_BEGIN

/// Wraps an encoder factory: H.264 encoders come back reporting [low]/[high] as their quality-scaler thresholds
/// (screen sharing keeps the SDK's); every other codec comes back as the inner factory made it.
@interface AntennaVideoEncoderFactory : NSObject <RTCVideoEncoderFactory>

/// The thresholds calls use: libwebrtc steps the resolution down while the average QP stays above `high` and back up
/// below `low`.
+ (int)h264Low;
+ (int)h264High;

- (instancetype)initWithFactory:(id<RTCVideoEncoderFactory>)inner;

@end

NS_ASSUME_NONNULL_END
