// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc), iOS and macOS: draws a video frame into the
// texture Flutter shows, upright and, when the frame is smaller than [AntennaFrameScaler targetLongSide], scaled up
// with a Lanczos filter on the GPU. A call that steps down to 720p or 540p on a weak link then looks softer, not
// blurred by a bilinear stretch (Flutter samples textures bilinearly): +2–3 dB against the 1080p original on the bench
// (docs/research/facetime-video.md).
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

NS_ASSUME_NONNULL_BEGIN

@interface AntennaFrameScaler : NSObject

/// The long side frames are scaled up to (1920: the size of the best call picture). Larger frames keep their size.
+ (int)targetLongSide;

/// The size of the texture for an upright frame of [size]: [size] itself, or scaled up so the long side is
/// [targetLongSide], with even sides.
+ (CGSize)outputSizeFor:(CGSize)size;

/// Draws [frame] upright into [output] (32BGRA; the frame fills it) on the GPU. Only for a frame whose buffer is a
/// whole CVPixelBuffer (what VideoToolbox decodes and the camera captures); returns NO for any other, which the caller
/// converts on the CPU and passes to [drawUpright:into:].
- (BOOL)drawFrame:(RTCVideoFrame*)frame into:(CVPixelBufferRef)output;

/// Draws an upright [source] (any format Core Image reads) into [output], scaled to fill it.
- (void)drawUpright:(CVPixelBufferRef)source into:(CVPixelBufferRef)output;

@end

NS_ASSUME_NONNULL_END
