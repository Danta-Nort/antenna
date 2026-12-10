// SPDX-License-Identifier: AGPL-3.0-only
// The checks of what a call recording writes while the microphone is muted or the camera is off
// (AntennaRecordingSwitch.m from the vendored plugin, used by AntennaLocalRecorder.m), run by
// tools/recording-compose-check.sh on a Mac. The silence is the incoming buffer's format and length with every sample
// zero, and leaves the incoming buffer as it was; the black frame is the size asked for, NV12 video range, Y 16 and
// Cb Cr 128 everywhere. Negative controls: the same measures say "not silent" of a tone and "not black" of a gray
// frame. No window and no sound.
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>

#import "AntennaRecordingSwitch.h"

static int failures = 0;

static void check(BOOL ok, NSString* what) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", what.UTF8String);
  if (!ok) failures++;
}

static AVAudioPCMBuffer* tone(AVAudioFormat* fmt, AVAudioFrameCount n) {
  AVAudioPCMBuffer* b = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:n];
  b.frameLength = n;
  for (AVAudioChannelCount c = 0; c < fmt.channelCount; c++) {
    for (AVAudioFrameCount i = 0; i < n; i++) {
      double s = sin(2 * M_PI * 440 * i / fmt.sampleRate) * 0.5;
      if (b.floatChannelData != NULL) b.floatChannelData[c][i] = (float)s;
      if (b.int16ChannelData != NULL) b.int16ChannelData[c][i] = (int16_t)(s * 32767);
    }
  }
  return b;
}

/// The loudest sample of every channel, as a fraction of full scale.
static double peak(AVAudioPCMBuffer* b) {
  double p = 0;
  for (AVAudioChannelCount c = 0; c < b.format.channelCount; c++) {
    for (AVAudioFrameCount i = 0; i < b.frameLength; i++) {
      double s = b.floatChannelData != NULL ? fabs(b.floatChannelData[c][i]) : fabs(b.int16ChannelData[c][i] / 32768.0);
      if (s > p) p = s;
    }
  }
  return p;
}

/// Whether every byte of the visible picture is the given luma and chroma.
static BOOL solid(CVPixelBufferRef px, uint8_t y, uint8_t c) {
  CVPixelBufferLockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
  BOOL ok = YES;
  size_t w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px);
  for (size_t plane = 0; plane < 2 && ok; plane++) {
    const uint8_t* base = CVPixelBufferGetBaseAddressOfPlane(px, plane);
    size_t stride = CVPixelBufferGetBytesPerRowOfPlane(px, plane);
    size_t rows = plane == 0 ? h : (h + 1) / 2;
    size_t cols = plane == 0 ? w : 2 * ((w + 1) / 2);
    for (size_t r = 0; r < rows && ok; r++) {
      for (size_t x = 0; x < cols && ok; x++) ok = base[r * stride + x] == (plane == 0 ? y : c);
    }
  }
  CVPixelBufferUnlockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
  return ok;
}

int main(void) {
  @autoreleasepool {
    // The tap's buffers: WebRTC's capture post-processing gives mono float or int16 at the session's rate
    NSArray<AVAudioFormat*>* formats = @[
      [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:48000 channels:1 interleaved:NO],
      [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16 sampleRate:48000 channels:1 interleaved:YES],
      [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:44100 channels:2 interleaved:NO],
    ];
    for (AVAudioFormat* fmt in formats) {
      AVAudioPCMBuffer* in = tone(fmt, 480);
      NSString* name = [NSString stringWithFormat:@"%.0f Hz, %u channel(s), format %ld", fmt.sampleRate,
                                                  fmt.channelCount, (long)fmt.commonFormat];
      check(peak(in) > 0.4, [NSString stringWithFormat:@"negative control, %@: a tone is not silent", name]);
      AVAudioPCMBuffer* out = AntennaSilenceLike(in);
      check(out != nil && [out.format isEqual:fmt] && out.frameLength == in.frameLength,
            [NSString stringWithFormat:@"%@: silence of the same format and length", name]);
      check(out != nil && peak(out) == 0, [NSString stringWithFormat:@"%@: every sample zero", name]);
      check(peak(in) > 0.4, [NSString stringWithFormat:@"%@: the incoming buffer is left as it was", name]);
    }

    for (NSArray<NSNumber*>* size in @[ @[ @1280, @720 ], @[ @1920, @1080 ], @[ @480, @640 ], @[ @641, @479 ] ]) {
      size_t w = size[0].unsignedIntegerValue, h = size[1].unsignedIntegerValue;
      NSString* name = [NSString stringWithFormat:@"%zux%zu", w, h];
      CVPixelBufferRef px = AntennaBlackPixelBuffer(w, h);
      check(px != NULL, [NSString stringWithFormat:@"%@: a black frame", name]);
      if (px == NULL) continue;
      check(CVPixelBufferGetWidth(px) == w && CVPixelBufferGetHeight(px) == h,
            [NSString stringWithFormat:@"%@: the size asked for", name]);
      check(CVPixelBufferGetPixelFormatType(px) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [NSString stringWithFormat:@"%@: NV12 video range", name]);
      check(CVPixelBufferGetIOSurface(px) != NULL, [NSString stringWithFormat:@"%@: IOSurface-backed", name]);
      check(solid(px, 16, 128), [NSString stringWithFormat:@"%@: Y 16, Cb Cr 128 everywhere", name]);
      // Negative control: a gray frame is not black to the same measure
      CVPixelBufferLockBaseAddress(px, 0);
      uint8_t* luma = CVPixelBufferGetBaseAddressOfPlane(px, 0);
      luma[CVPixelBufferGetBytesPerRowOfPlane(px, 0) * (h / 2) + w / 2] = 128;
      CVPixelBufferUnlockBaseAddress(px, 0);
      check(!solid(px, 16, 128), [NSString stringWithFormat:@"negative control, %@: one gray pixel is seen", name]);
      CVPixelBufferRelease(px);
    }
    check(AntennaBlackPixelBuffer(0, 720) == NULL, @"no frame of no size");
  }
  printf("%s\n", failures == 0 ? "PASS recording switch" : "FAIL recording switch");
  return failures == 0 ? 0 : 1;
}
