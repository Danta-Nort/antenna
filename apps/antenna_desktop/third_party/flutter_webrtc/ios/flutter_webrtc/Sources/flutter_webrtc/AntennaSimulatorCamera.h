// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; iOS simulator only). The simulator has no
// camera, so getUserMedia gives a video call no picture there. Started with ANTENNA_SIM_CAMERA=1 in its environment
// (the group call rig, tools/groupcall-rig/ios_side.sh), the app gets a drawn moving pattern as its camera instead:
// the same video source, track and sender path as the camera's, only the frames are drawn. Nothing of it is built for
// a device.
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#import <WebRTC/WebRTC.h>

#if TARGET_OS_SIMULATOR

NS_ASSUME_NONNULL_BEGIN

@interface AntennaSimulatorCamera : NSObject

/// Whether the app was started with ANTENNA_SIM_CAMERA=1.
+ (BOOL)enabled;

/// Feeds `source` 320×180 frames at 15 per second, as a camera's capturer does, from a thread of its own.
- (instancetype)initWithSource:(RTCVideoSource*)source;
- (void)start;
/// Stops the frames; safe to call more than once.
- (void)stop;

@end

NS_ASSUME_NONNULL_END

#endif
