// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; the same file is in the macOS tree). One
// picture track for a whole call recording (AntennaLocalRecorder.m, D-176): the writer's input takes one size and one
// orientation (its transform), both from the first frame, but the camera's frames turn with the phone (the capturer
// reads the device's orientation) and a flip to the other camera may change their size. So a frame that comes another
// way is turned to the first frame's orientation and, when its shape still differs, scaled to fit inside its size,
// the rest black, as a picture that changes shape on a call is shown.
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// `source` turned clockwise by `turn` degrees (0, 90, 180 or 270, as it is seen) and fitted inside `width`×`height`
/// on black, in the source's pixel format, IOSurface-backed. Owned by the caller (CVPixelBufferRelease); NULL when it
/// cannot be made.
CVPixelBufferRef _Nullable AntennaFitPixelBuffer(CVPixelBufferRef source, int turn, size_t width, size_t height,
                                                 CIContext* context);

/// A context for AntennaFitPixelBuffer that keeps the values as they are (no color management).
CIContext* AntennaFitContext(void);

NS_ASSUME_NONNULL_END
