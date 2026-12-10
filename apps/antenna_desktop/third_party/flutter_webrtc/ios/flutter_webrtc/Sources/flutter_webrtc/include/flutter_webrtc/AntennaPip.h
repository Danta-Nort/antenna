// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc), iOS only: Picture in Picture for a video
// call and the camera while the app is in the background (Antenna CALLS.md §2.12).
#import <Foundation/Foundation.h>

#if TARGET_OS_IPHONE
#import <Flutter/Flutter.h>

@class FlutterWebRTCPlugin;

@interface AntennaPip : NSObject

/// Serves the `antenna/pip` channel for the plugin's peer connections.
+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger>* _Nonnull)messenger
                       plugin:(FlutterWebRTCPlugin* _Nonnull)plugin;

@end
#endif
