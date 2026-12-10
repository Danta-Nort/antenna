// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc): records this device's own camera and
// microphone during a call, at capture quality, for a recording everyone agreed to (Antenna PROTOCOL §26.8, D-176).
#import <Foundation/Foundation.h>

#if TARGET_OS_IPHONE
#import <Flutter/Flutter.h>
#elif TARGET_OS_OSX
#import <FlutterMacOS/FlutterMacOS.h>
#endif

@class FlutterWebRTCPlugin;

@interface AntennaLocalRecorder : NSObject

/// Serves the `antenna/recorder` channel for the plugin's local tracks.
+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger>* _Nonnull)messenger
                       plugin:(FlutterWebRTCPlugin* _Nonnull)plugin;

@end
