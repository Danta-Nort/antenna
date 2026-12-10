// SPDX-License-Identifier: AGPL-3.0-only
// On a Mac: checks the vendored plugin's AntennaFrameScaler against the renderer's CPU path (libyuv: to I420, rotate,
// to BGRA), for each of WebRTC's four rotations, at the frame's own size and scaled up from half size; prints the
// PSNR of luma between the two (a wrong turn or colour reads far below 30 dB) and the time per frame.
//
//   scaler_check <clip.nv12 1920x1080>     (built and run by tools/video-bench/scaler_check.sh; with
//   SCALER_CHECK_LIBRARY defined it is the codec probe's AntennaScalerCheck() for an iPhone instead)
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <WebRTC/RTCYUVHelper.h>
#import <WebRTC/WebRTC.h>
#import "AntennaFrameScaler.h"

int AntennaScalerCheck(CVPixelBufferRef source);

#include <math.h>
#include <stdio.h>
#include <time.h>

static CVPixelBufferRef MakeBuffer(int w, int h, OSType format) {
  CVPixelBufferRef pb = NULL;
  NSDictionary* attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
  CVPixelBufferCreate(NULL, w, h, format, (__bridge CFDictionaryRef)attrs, &pb);
  return pb;
}

/// [source] (NV12, 1920x1080) shrunk by an integer [shrink] (1 or 2) by dropping pixels.
static CVPixelBufferRef Shrunk(CVPixelBufferRef source, int shrink) {
  const int W = 1920, H = 1080;
  int w = W / shrink, h = H / shrink;
  CVPixelBufferRef pb = MakeBuffer(w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
  CVPixelBufferLockBaseAddress(pb, 0);
  CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
  const uint8_t* sy = CVPixelBufferGetBaseAddressOfPlane(source, 0);
  size_t sys = CVPixelBufferGetBytesPerRowOfPlane(source, 0);
  const uint8_t* suv = CVPixelBufferGetBaseAddressOfPlane(source, 1);
  size_t suvs = CVPixelBufferGetBytesPerRowOfPlane(source, 1);
  uint8_t* y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  for (int r = 0; r < h; r++)
    for (int c = 0; c < w; c++) y[r * ys + c] = sy[(r * shrink) * sys + c * shrink];
  uint8_t* uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
  size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  for (int r = 0; r < h / 2; r++)
    for (int c = 0; c < w / 2; c++) {
      uv[r * uvs + 2 * c] = suv[(r * shrink) * suvs + 2 * c * shrink];
      uv[r * uvs + 2 * c + 1] = suv[(r * shrink) * suvs + 2 * c * shrink + 1];
    }
  CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
  CVPixelBufferUnlockBaseAddress(pb, 0);
  return pb;
}

/// Frame [index] of a raw NV12 1920x1080 clip in a pixel buffer.
static CVPixelBufferRef ClipFrame(NSData* clip, int index) {
  const int W = 1920, H = 1080;
  CVPixelBufferRef pb = MakeBuffer(W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
  CVPixelBufferLockBaseAddress(pb, 0);
  const uint8_t* src = (const uint8_t*)clip.bytes + (size_t)index * W * H * 3 / 2;
  for (int plane = 0; plane < 2; plane++) {
    uint8_t* dst = CVPixelBufferGetBaseAddressOfPlane(pb, plane);
    size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
    for (int r = 0; r < (plane ? H / 2 : H); r++) memcpy(dst + r * stride, src + (plane ? W * H : 0) + r * W, W);
  }
  CVPixelBufferUnlockBaseAddress(pb, 0);
  return pb;
}

/// The renderer's CPU path (FlutterRTCVideoRenderer copyI420ToCVPixelBuffer): to I420, rotate, to BGRA.
static CVPixelBufferRef CpuPath(RTCVideoFrame* frame) {
  id<RTCI420Buffer> src = [frame.buffer toI420];
  int w = src.width, h = src.height;
  BOOL turn = frame.rotation == RTCVideoRotation_90 || frame.rotation == RTCVideoRotation_270;
  RTCI420Buffer* rotated = [[RTCI420Buffer alloc] initWithWidth:turn ? h : w height:turn ? w : h];
  [RTCYUVHelper I420Rotate:src.dataY srcStrideY:src.strideY srcU:src.dataU srcStrideU:src.strideU srcV:src.dataV
                srcStrideV:src.strideV dstY:(uint8_t*)rotated.dataY dstStrideY:rotated.strideY
                      dstU:(uint8_t*)rotated.dataU dstStrideU:rotated.strideU dstV:(uint8_t*)rotated.dataV
                dstStrideV:rotated.strideV width:w height:h mode:frame.rotation];
  CVPixelBufferRef out = MakeBuffer(rotated.width, rotated.height, kCVPixelFormatType_32BGRA);
  CVPixelBufferLockBaseAddress(out, 0);
  [RTCYUVHelper I420ToARGB:rotated.dataY srcStrideY:rotated.strideY srcU:rotated.dataU srcStrideU:rotated.strideU
                      srcV:rotated.dataV srcStrideV:rotated.strideV dstARGB:CVPixelBufferGetBaseAddress(out)
             dstStrideARGB:(int)CVPixelBufferGetBytesPerRow(out) width:rotated.width height:rotated.height];
  CVPixelBufferUnlockBaseAddress(out, 0);
  return out;
}

static double Psnr(CVPixelBufferRef a, CVPixelBufferRef b) {
  CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
  CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
  size_t w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a);
  if (w != CVPixelBufferGetWidth(b) || h != CVPixelBufferGetHeight(b)) return -1;
  const uint8_t* pa = CVPixelBufferGetBaseAddress(a);
  const uint8_t* pb = CVPixelBufferGetBaseAddress(b);
  size_t sa = CVPixelBufferGetBytesPerRow(a), sb = CVPixelBufferGetBytesPerRow(b);
  double se = 0;
  for (size_t r = 0; r < h; r++)
    for (size_t c = 0; c < w; c++) {
      const uint8_t* x = pa + r * sa + c * 4;
      const uint8_t* y = pb + r * sb + c * 4;
      double ya = 0.114 * x[0] + 0.587 * x[1] + 0.299 * x[2];
      double yb = 0.114 * y[0] + 0.587 * y[1] + 0.299 * y[2];
      se += (ya - yb) * (ya - yb);
    }
  CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
  CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
  return 10 * log10(255.0 * 255.0 / (se / (w * h)));
}

static double Now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

int AntennaScalerCheck(CVPixelBufferRef source) {
  @autoreleasepool {
    AntennaFrameScaler* scaler = [[AntennaFrameScaler alloc] init];
    int failures = 0;
    const RTCVideoRotation turns[] = {RTCVideoRotation_0, RTCVideoRotation_90, RTCVideoRotation_180,
                                      RTCVideoRotation_270};
    for (int shrink = 1; shrink <= 2; shrink++) {
      for (int i = 0; i < 4; i++) {
        CVPixelBufferRef nv12 = Shrunk(source, shrink);
        RTCVideoFrame* frame =
            [[RTCVideoFrame alloc] initWithBuffer:[[RTCCVPixelBuffer alloc] initWithPixelBuffer:nv12]
                                         rotation:turns[i]
                                      timeStampNs:0];
        CVPixelBufferRef cpu = CpuPath(frame);
        CGSize upright = CGSizeMake(CVPixelBufferGetWidth(cpu), CVPixelBufferGetHeight(cpu));
        CGSize size = [AntennaFrameScaler outputSizeFor:upright];
        CVPixelBufferRef gpu = MakeBuffer(size.width, size.height, kCVPixelFormatType_32BGRA);
        // The reference at the output size: the CPU picture, scaled by the same filter.
        CVPixelBufferRef reference = MakeBuffer(size.width, size.height, kCVPixelFormatType_32BGRA);
        [scaler drawUpright:cpu into:reference];
        BOOL drawn = [scaler drawFrame:frame into:gpu];
        double psnr = Psnr(gpu, reference);
        BOOL ok = drawn && psnr > 35;
        if (!ok) failures++;
        double t0 = Now();
        for (int k = 0; k < 60; k++) [scaler drawFrame:frame into:gpu];
        double ms = (Now() - t0) / 60 * 1000;
        double c0 = Now();
        for (int k = 0; k < 20; k++) CVPixelBufferRelease(CpuPath(frame));
        double cpuMs = (Now() - c0) / 20 * 1000;
        printf("PROBE scaler %s %4dx%-4d rot %3d -> %4.0fx%-4.0f  PSNR vs CPU path %5.1f dB  gpu %.2f ms/frame  cpu path %.2f ms\n",
               ok ? "PASS" : "FAIL", 1920 / shrink, 1080 / shrink, (int)turns[i], size.width, size.height, psnr, ms,
               cpuMs);
        CVPixelBufferRelease(nv12);
        CVPixelBufferRelease(cpu);
        CVPixelBufferRelease(gpu);
        CVPixelBufferRelease(reference);
      }
    }
    // A software decoder's frame (I420, not a CVPixelBuffer) must be refused, so the renderer takes the CPU path.
    RTCI420Buffer* soft = [[RTCI420Buffer alloc] initWithWidth:64 height:36];
    RTCVideoFrame* softFrame = [[RTCVideoFrame alloc] initWithBuffer:soft rotation:RTCVideoRotation_0 timeStampNs:0];
    CVPixelBufferRef out = MakeBuffer(64, 36, kCVPixelFormatType_32BGRA);
    BOOL refused = ![scaler drawFrame:softFrame into:out];
    printf("PROBE scaler %s an I420 frame goes to the CPU path\n", refused ? "PASS" : "FAIL");
    if (!refused) failures++;
    CVPixelBufferRelease(out);
    printf("PROBE scaler %s\n", failures ? "FAILED" : "ALL PASS");
    fflush(stdout);
    return failures ? 1 : 0;
  }
}

#ifndef SCALER_CHECK_LIBRARY
int main(int argc, const char* argv[]) {
  NSData* clip = [NSData dataWithContentsOfFile:@(argv[1]) options:NSDataReadingMappedAlways error:nil];
  CVPixelBufferRef frame = ClipFrame(clip, 40);
  int result = AntennaScalerCheck(frame);
  CVPixelBufferRelease(frame);
  return result;
}
#endif
