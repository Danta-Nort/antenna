// SPDX-License-Identifier: AGPL-3.0-only
// The plugin's AntennaFrameScaler checked against the renderer's CPU path (tools/video-bench/scaler_check.m), here so
// the codec probe can run it on an iPhone. The run script copies the sources next to this header.
#import <CoreVideo/CoreVideo.h>

/// 0 when every case passes; prints "PROBE scaler …" lines. [source]: an NV12 1920x1080 frame.
int AntennaScalerCheck(CVPixelBufferRef source);
