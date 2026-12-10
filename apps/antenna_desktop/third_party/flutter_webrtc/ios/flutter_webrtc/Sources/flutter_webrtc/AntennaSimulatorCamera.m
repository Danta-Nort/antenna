// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin: the simulator's stand-in camera (AntennaSimulatorCamera.h says when).
#import "AntennaSimulatorCamera.h"

#if TARGET_OS_SIMULATOR

#import <CoreVideo/CoreVideo.h>

#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static const int kWidth = 320;
static const int kHeight = 180;
static const double kFps = 15.0;

static double AntennaNow(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

@implementation AntennaSimulatorCamera {
  RTCVideoSource* _source;
  RTCVideoCapturer* _capturer;
  CVPixelBufferPoolRef _pool;
  NSLock* _lock;
  BOOL _running;
}

+ (BOOL)enabled {
  const char* v = getenv("ANTENNA_SIM_CAMERA");
  return v != NULL && strcmp(v, "1") == 0;
}

- (instancetype)initWithSource:(RTCVideoSource*)source {
  if ((self = [super init])) {
    _source = source;
    _capturer = [[RTCVideoCapturer alloc] initWithDelegate:source];
    _lock = [NSLock new];
    NSDictionary* attrs = @{
      (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
      (id)kCVPixelBufferWidthKey : @(kWidth),
      (id)kCVPixelBufferHeightKey : @(kHeight),
      (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &_pool);
  }
  return self;
}

- (void)dealloc {
  if (_pool) CVPixelBufferPoolRelease(_pool);
}

- (BOOL)running {
  [_lock lock];
  BOOL r = _running;
  [_lock unlock];
  return r;
}

- (void)start {
  [_lock lock];
  if (_running || !_pool) {
    [_lock unlock];
    return;
  }
  _running = YES;
  [_lock unlock];
  // The thread holds the camera until stop: a track's stop handler is what ends it
  [NSThread detachNewThreadWithBlock:^{
    double start = AntennaNow();
    for (long k = 0; [self running]; k++) {
      double wait = start + k / kFps - AntennaNow();
      if (wait > 0) usleep((useconds_t)(wait * 1e6));
      CVPixelBufferRef pb = NULL;
      if (CVPixelBufferPoolCreatePixelBuffer(NULL, self->_pool, &pb) != kCVReturnSuccess) continue;
      CVPixelBufferLockBaseAddress(pb, 0);
      uint8_t* y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
      size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
      for (int r = 0; r < kHeight; r++) {
        for (int c = 0; c < kWidth; c++) y[r * ys + c] = (uint8_t)((r + c + 4 * k) & 0xff);
      }
      uint8_t* uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
      size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
      for (int r = 0; r < kHeight / 2; r++) memset(uv + r * uvs, 128, kWidth);
      CVPixelBufferUnlockBaseAddress(pb, 0);
      RTCCVPixelBuffer* b = [[RTCCVPixelBuffer alloc] initWithPixelBuffer:pb];
      RTCVideoFrame* f = [[RTCVideoFrame alloc] initWithBuffer:b
                                                      rotation:RTCVideoRotation_0
                                                   timeStampNs:(int64_t)(AntennaNow() * 1e9)];
      [self->_source capturer:self->_capturer didCaptureVideoFrame:f];
      CVPixelBufferRelease(pb);
    }
  }];
}

- (void)stop {
  [_lock lock];
  _running = NO;
  [_lock unlock];
}

@end

#endif
