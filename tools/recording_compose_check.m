// SPDX-License-Identifier: AGPL-3.0-only
// The checks of a call recording's composed video (docs/proposals/RECORDING.md §4, D-176), run by
// tools/recording-compose-check.sh on a Mac: AntennaRecordingComposer.m from the vendored plugin, over two sides made
// here with a known event (a white flash and a click), so alignment, layout and sound are measured, not looked at.
// No window and no sound: everything is files in the folder given as the first argument.
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>

#import "AntennaRecordingComposer.h"

static int failures = 0;

static void check(BOOL ok, NSString* what) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", what.UTF8String);
  if (!ok) failures++;
}

static const int32_t kFps = 30;
static const double kFlashSec = 0.1;
static const double kClickSec = 0.02;

// One side of a call as a recorder would leave it: `w`×`h` H.264 at 30 frames a second (stored landscape and turned
// upright by its track transform when `portrait`, as a phone's camera does), a mono microphone at `rate`; gray, with a
// white flash and a 1 kHz click at `eventSec`. No video when `w` is 0 (a voice-only side, `.m4a`).
static BOOL makeSide(NSString* path, int w, int h, BOOL portrait, double rate, double eventSec, double durSec) {
  [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
  BOOL video = w > 0;
  NSError* e = nil;
  AVAssetWriter* writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path]
                                                   fileType:video ? AVFileTypeQuickTimeMovie : AVFileTypeAppleM4A
                                                      error:&e];
  if (writer == nil) return NO;
  AVAssetWriterInput* vin = nil;
  AVAssetWriterInputPixelBufferAdaptor* adaptor = nil;
  if (video) {
    vin = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                             outputSettings:@{
                                               AVVideoCodecKey : AVVideoCodecTypeH264,
                                               AVVideoWidthKey : @(w),
                                               AVVideoHeightKey : @(h),
                                             }];
    vin.expectsMediaDataInRealTime = NO;
    if (portrait) vin.transform = CGAffineTransformMakeRotation(M_PI_2);
    adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vin
                                   sourcePixelBufferAttributes:@{
                                     (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
                                     (id)kCVPixelBufferWidthKey : @(w),
                                     (id)kCVPixelBufferHeightKey : @(h),
                                   }];
    [writer addInput:vin];
  }
  AVAssetWriterInput* ain = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                               outputSettings:@{
                                                                 AVFormatIDKey : @(kAudioFormatMPEG4AAC),
                                                                 AVSampleRateKey : @(rate),
                                                                 AVNumberOfChannelsKey : @1,
                                                                 AVEncoderBitRateKey : @96000,
                                                               }];
  ain.expectsMediaDataInRealTime = NO;
  [writer addInput:ain];
  if (![writer startWriting]) return NO;
  [writer startSessionAtSourceTime:kCMTimeZero];

  AudioStreamBasicDescription asbd = {0};
  asbd.mSampleRate = rate;
  asbd.mFormatID = kAudioFormatLinearPCM;
  asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
  asbd.mBytesPerPacket = 4;
  asbd.mFramesPerPacket = 1;
  asbd.mBytesPerFrame = 4;
  asbd.mChannelsPerFrame = 1;
  asbd.mBitsPerChannel = 32;
  CMAudioFormatDescriptionRef afd = NULL;
  CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL, 0, NULL, NULL, &afd);

  int frames = video ? (int)(durSec * kFps) : 0;
  int64_t samples = (int64_t)(durSec * rate);
  const int chunk = 1024;
  int vi = 0;
  int64_t ai = 0;
  while (vi < frames || ai < samples) {
    double vt = (double)vi / kFps, at = (double)ai / rate;
    if (vi < frames && vin.readyForMoreMediaData && (vt <= at || ai >= samples)) {
      CVPixelBufferRef pb = NULL;
      CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &pb);
      if (pb == NULL) return NO;
      CVPixelBufferLockBaseAddress(pb, 0);
      uint8_t v = (vt >= eventSec && vt < eventSec + kFlashSec) ? 235 : 64;
      uint8_t* base = CVPixelBufferGetBaseAddress(pb);
      size_t row = CVPixelBufferGetBytesPerRow(pb);
      for (int y = 0; y < h; y++) {
        memset(base + y * row, v, (size_t)w * 4);
        for (int x = 0; x < w; x++) base[y * row + x * 4 + 3] = 255;
      }
      CVPixelBufferUnlockBaseAddress(pb, 0);
      BOOL ok = [adaptor appendPixelBuffer:pb withPresentationTime:CMTimeMake(vi, kFps)];
      CVPixelBufferRelease(pb);
      if (!ok) return NO;
      vi++;
    } else if (ai < samples && ain.readyForMoreMediaData) {
      int n = (int)MIN((int64_t)chunk, samples - ai);
      float* pcm = calloc((size_t)n, sizeof(float));
      for (int k = 0; k < n; k++) {
        double t = (double)(ai + k) / rate;
        if (t >= eventSec && t < eventSec + kClickSec) pcm[k] = (float)(0.5 * sin(2 * M_PI * 1000 * (t - eventSec)));
      }
      CMBlockBufferRef bb = NULL;
      CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, pcm, (size_t)n * 4, kCFAllocatorMalloc, NULL, 0,
                                         (size_t)n * 4, 0, &bb);
      CMSampleBufferRef sb = NULL;
      CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, bb, afd, n,
                                                           CMTimeMake(ai, (int32_t)rate), NULL, &sb);
      BOOL ok = sb != NULL && [ain appendSampleBuffer:sb];
      if (sb != NULL) CFRelease(sb);
      CFRelease(bb);
      if (!ok) return NO;
      ai += n;
    } else {
      usleep(1000);
    }
  }
  [vin markAsFinished];
  [ain markAsFinished];
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  [writer finishWritingWithCompletionHandler:^{
    dispatch_semaphore_signal(sem);
  }];
  dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
  CFRelease(afd);
  return writer.status == AVAssetWriterStatusCompleted;
}

static NSString* compose(NSString* dir, NSString* left, NSString* right, double deltaMs, NSError** error) {
  [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
  __block NSString* out = nil;
  __block NSError* err = nil;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  [AntennaRecordingComposer composeIn:dir
                                 left:left
                                right:right
                              deltaMs:deltaMs
                                 done:^(NSString* p, NSError* e) {
                                   out = p;
                                   err = e;
                                   dispatch_semaphore_signal(sem);
                                 }];
  dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
  if (error != NULL) *error = err;
  return out;
}

// What the composed file shows: the first bright frame of each half, the brightness at points of the frame where both
// halves flash, and where the mixed sound first rises, all in seconds of the composed timeline.
typedef struct {
  double leftFlash, rightFlash;
  double corners;  // the darkest of the halves' corners and the edges next to the divider in the flash frame
  double divider;  // the brightest point of the divider line in that frame
  double click;    // where the mixed sound first rises
  double stray;    // the loudest sound away from the click
} Seen;

static double luma(const uint8_t* base, size_t row, int x, int y) {
  const uint8_t* p = base + (size_t)y * row + (size_t)x * 4;
  return (p[0] + p[1] + p[2]) / 3.0;
}

static Seen look(NSString* path, double expectClick) {
  Seen s = {-1, -1, -1, -1, -1, 0};
  AVURLAsset* asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
  AVAssetTrack* v = [[asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
  if (v != nil) {
    AVAssetReader* r = [AVAssetReader assetReaderWithAsset:asset error:nil];
    AVAssetReaderTrackOutput* o = [AVAssetReaderTrackOutput
        assetReaderTrackOutputWithTrack:v
                         outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)}];
    [r addOutput:o];
    [r startReading];
    CMSampleBufferRef sb;
    while ((sb = [o copyNextSampleBuffer]) != NULL) {
      double t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb));
      CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
      CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
      const uint8_t* base = CVPixelBufferGetBaseAddress(pb);
      size_t row = CVPixelBufferGetBytesPerRow(pb);
      BOOL l = luma(base, row, 480, 540) > 150, rr = luma(base, row, 1440, 540) > 150;
      if (l && s.leftFlash < 0) s.leftFlash = t;
      if (rr && s.rightFlash < 0) s.rightFlash = t;
      if (l && rr && s.corners < 0) {
        int pts[][2] = {{4, 4}, {4, 1075}, {950, 4}, {950, 1075}, {970, 4}, {970, 1075}, {1915, 4}, {1915, 1075}};
        double low = 255;
        for (size_t i = 0; i < sizeof pts / sizeof pts[0]; i++) low = MIN(low, luma(base, row, pts[i][0], pts[i][1]));
        s.corners = low;
        double high = 0;
        for (int y = 10; y < 1080; y += 100) high = MAX(high, luma(base, row, 960, y));
        s.divider = high;
      }
      CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
      CFRelease(sb);
    }
  }
  NSData* pcm = [AntennaRecordingComposer pcmOf:path rate:48000 seconds:0];
  const float* x = pcm.bytes;
  NSUInteger n = pcm.length / sizeof(float);
  for (NSUInteger i = 0; i < n; i++) {
    double t = i / 48000.0;
    if (s.click < 0 && fabsf(x[i]) > 0.1f) s.click = t;
    if (fabs(t - expectClick) > 0.1) s.stray = MAX(s.stray, fabsf(x[i]));
  }
  return s;
}

static void checkFormat(NSString* path, BOOL video, double durSec, NSString* label) {
  AVURLAsset* asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
  AVAssetTrack* a = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
  const AudioStreamBasicDescription* asbd =
      a == nil ? NULL
               : CMAudioFormatDescriptionGetStreamBasicDescription(
                     (__bridge CMAudioFormatDescriptionRef)a.formatDescriptions.firstObject);
  check(asbd != NULL && asbd->mSampleRate == 48000 && asbd->mChannelsPerFrame == 2,
        [NSString stringWithFormat:@"%@: sound is 48 kHz stereo (%.0f Hz, %u channels)", label,
                                   asbd ? asbd->mSampleRate : 0, asbd ? asbd->mChannelsPerFrame : 0]);
  double d = CMTimeGetSeconds(asset.duration);
  check(fabs(d - durSec) < 0.1, [NSString stringWithFormat:@"%@: lasts %.2f s (want %.2f)", label, d, durSec]);
  AVAssetTrack* v = [[asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
  if (!video) {
    check(v == nil, [NSString stringWithFormat:@"%@: no picture in a voice-only recording", label]);
    return;
  }
  FourCharCode codec = v == nil ? 0
                                : CMFormatDescriptionGetMediaSubType(
                                      (__bridge CMFormatDescriptionRef)v.formatDescriptions.firstObject);
  char cc[5] = {(char)(codec >> 24), (char)(codec >> 16), (char)(codec >> 8), (char)codec, 0};
  check(v != nil && v.naturalSize.width == 1920 && v.naturalSize.height == 1080 &&
            (codec == kCMVideoCodecType_HEVC || codec == kCMVideoCodecType_H264),
        [NSString stringWithFormat:@"%@: picture is 1920x1080 %s (%.0fx%.0f)", label, cc, v.naturalSize.width,
                                   v.naturalSize.height]);
  check(v != nil && fabs(v.nominalFrameRate - kFps) < 1,
        [NSString stringWithFormat:@"%@: %.1f frames a second", label, v.nominalFrameRate]);
}

// Both events land on `at` of the composed timeline: within one frame for the picture, 5 ms for the sound.
static BOOL aligned(Seen s, double at) {
  double frame = 1.0 / kFps + 0.005;
  return fabs(s.leftFlash - at) <= frame && fabs(s.rightFlash - at) <= frame && fabs(s.click - at) <= 0.005 &&
         s.stray < 0.02;
}

int main(int argc, const char* argv[]) {
  @autoreleasepool {
    if (argc < 2) {
      fprintf(stderr, "usage: %s <work folder>\n", argv[0]);
      return 2;
    }
    NSString* work = @(argv[1]);
    NSString* a = [work stringByAppendingPathComponent:@"a.mov"];
    NSString* b = [work stringByAppendingPathComponent:@"b.mov"];
    NSString* va = [work stringByAppendingPathComponent:@"a.m4a"];
    NSString* vb = [work stringByAppendingPathComponent:@"b.m4a"];
    // A: a landscape camera with a 48 kHz microphone, event 2.0 s after it started. B: a portrait phone with a
    // 44.1 kHz microphone that started 0.5 s later, so its event is at 1.5 s of its own file.
    check(makeSide(a, 1280, 720, NO, 48000, 2.0, 4.0) && makeSide(b, 1280, 720, YES, 44100, 1.5, 4.0) &&
              makeSide(va, 0, 0, NO, 48000, 2.0, 4.0) && makeSide(vb, 0, 0, NO, 44100, 1.5, 4.0),
          @"sides made");
    if (failures > 0) return 1;

    NSData* pcm = [AntennaRecordingComposer pcmOf:b rate:8000 seconds:0];
    const float* x = pcm.bytes;
    double first = -1;
    for (NSUInteger i = 0; i < pcm.length / sizeof(float); i++) {
      if (fabsf(x[i]) > 0.1f) {
        first = i / 8000.0;
        break;
      }
    }
    check(fabs(first - 1.5) <= 0.003, [NSString stringWithFormat:@"pcm: B's click at %.4f s of 8 kHz mono", first]);

    struct {
      NSString *label, *left, *right;
      double deltaMs;
      BOOL video;
    } cases[] = {
        {@"asker landscape, contact portrait (+500 ms)", a, b, 500, YES},
        {@"asker portrait, contact landscape (-500 ms)", b, a, -500, YES},
        {@"voice only (+500 ms)", va, vb, 500, NO},
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
      NSString* dir = [work stringByAppendingPathComponent:[NSString stringWithFormat:@"case%zu", i]];
      NSError* err = nil;
      NSString* out = compose(dir, cases[i].left, cases[i].right, cases[i].deltaMs, &err);
      check(out != nil && [out.lastPathComponent isEqualToString:cases[i].video ? @"call.mov" : @"call.m4a"],
            [NSString stringWithFormat:@"%@: composed %@ %@", cases[i].label, out.lastPathComponent ?: @"nothing",
                                       err.localizedDescription ?: @""]);
      if (out == nil) continue;
      NSArray* left = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
      check(left.count == 1, [NSString stringWithFormat:@"%@: only the finished file in the folder (%@)",
                                                        cases[i].label, [left componentsJoinedByString:@", "]]);
      checkFormat(out, cases[i].video, 4.5, cases[i].label);
      Seen s = look(out, 2.0);
      if (cases[i].video) {
        check(aligned(s, 2.0),
              [NSString stringWithFormat:@"%@: flash left %.3f s, right %.3f s, click %.4f s, stray %.3f (want 2.0)",
                                         cases[i].label, s.leftFlash, s.rightFlash, s.click, s.stray]);
        check(s.corners > 150, [NSString stringWithFormat:@"%@: both halves filled to their edges (darkest %.0f)",
                                                          cases[i].label, s.corners]);
        check(s.divider >= 0 && s.divider < 40,
              [NSString stringWithFormat:@"%@: a dark divider (brightest %.0f)", cases[i].label, s.divider]);
      } else {
        check(fabs(s.click - 2.0) <= 0.005 && s.stray < 0.02,
              [NSString stringWithFormat:@"%@: click %.4f s, stray %.3f (want 2.0)", cases[i].label, s.click,
                                         s.stray]);
      }
    }

    // Negative control: the same sides without the offset must be seen as misaligned, or the checks above prove
    // nothing.
    NSString* out = compose([work stringByAppendingPathComponent:@"control"], a, b, 0, NULL);
    Seen s = out == nil ? (Seen){-1, -1, -1, -1, -1, 1} : look(out, 2.0);
    check(out != nil && !aligned(s, 2.0) && fabs(s.rightFlash - 1.5) <= 0.04,
          [NSString stringWithFormat:@"control: without the offset the right flash is at %.3f s and is caught",
                                     s.rightFlash]);

    check(compose([work stringByAppendingPathComponent:@"none"], [work stringByAppendingPathComponent:@"missing.mov"],
                  [work stringByAppendingPathComponent:@"missing2.mov"], 0, NULL) == nil,
          @"missing files: refused");
    // A contact's sidecar that says its recording began an hour later: refused, not composed as an hour of black
    NSString* far = [work stringByAppendingPathComponent:@"far"];
    check(compose(far, va, vb, 3600000, NULL) == nil &&
              [[NSFileManager defaultManager] contentsOfDirectoryAtPath:far error:nil].count == 0,
          @"a shift of an hour: refused, nothing written");
    printf("%s: %d failed\n", failures == 0 ? "OK" : "FAILED", failures);
    return failures == 0 ? 0 : 1;
  }
}
