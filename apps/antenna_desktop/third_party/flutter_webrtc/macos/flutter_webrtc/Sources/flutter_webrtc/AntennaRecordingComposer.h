// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; the same file is in the macOS tree): the
// composed video of a call recording (docs/proposals/RECORDING.md §4, D-176). AVFoundation only, no WebRTC, so
// tools/recording-compose checks it on a Mac without a phone or a call.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AntennaRecordingComposer : NSObject

/// The first audio track of `path` as mono 32-bit float PCM at `rate` (at most `seconds` from the start; 0: all), for
/// alignment by cross-correlation; nil when the file has no audio or cannot be read.
+ (nullable NSData*)pcmOf:(NSString*)path rate:(double)rate seconds:(double)seconds;

/// Composes `left` and `right` side by side into `dir/call.mov` (`dir/call.m4a` when neither has video): 1920×1080,
/// HEVC where the device encodes it (otherwise H.264 High), both microphones mixed into 48 kHz stereo AAC. `right`
/// starts `deltaMs` after `left` on the composed timeline (negative: before). The file appears under its final name
/// only when it is complete. `done` runs on a background queue with the path or the error.
+ (void)composeIn:(NSString*)dir
             left:(NSString*)left
            right:(NSString*)right
          deltaMs:(double)deltaMs
             done:(void (^)(NSString* _Nullable path, NSError* _Nullable error))done;

@end

NS_ASSUME_NONNULL_END
