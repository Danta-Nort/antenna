// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; the same file is in the macOS tree). What a
// consented call recording (AntennaLocalRecorder.m) writes while this side's microphone is muted or its camera is off:
// silence and black, what the contact gets on the call. Mute and camera off only switch the tracks off, and the
// recorder's taps sit before that switch (the camera's capture path, the audio module's capture post-processing),
// so the recorder puts these in place of what it is handed.
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// A black frame of `width`×`height`: NV12 video range (Y 16, Cb and Cr 128), IOSurface-backed as a camera's frames
/// are. Owned by the caller (CVPixelBufferRelease); NULL when it cannot be made.
CVPixelBufferRef _Nullable AntennaBlackPixelBuffer(size_t width, size_t height);

/// A buffer of the same format and length as `buffer` holding silence (zeros); nil when it cannot be made.
AVAudioPCMBuffer* _Nullable AntennaSilenceLike(AVAudioPCMBuffer* buffer);

NS_ASSUME_NONNULL_END
