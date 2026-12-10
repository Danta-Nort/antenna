// SPDX-License-Identifier: AGPL-3.0-only
// The checks of a call recording's one picture track (AntennaRecordingFit.m from the vendored plugin, used by
// AntennaLocalRecorder.m), run by tools/recording-compose-check.sh on a Mac. A recording that starts with the iPhone
// in portrait (640×480 frames that stand upright turned 90°) gets frames turned another way (the phone turned to
// landscape, upside down) and of another size (another camera); each is fitted to the first frame's size and
// orientation, and read back upright: the picture's bright top-left quarter is top left, the picture fills the
// expected part and the rest is black. NV12 in video and full range, as the capturer delivers. Negative control: the
// same measure on a landscape frame taken as it comes says it is not upright. No window and no sound.
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>

#import "AntennaRecordingFit.h"

static int failures = 0;

static void check(BOOL ok, NSString* what) {
  printf("%s %s\n", ok ? "PASS" : "FAIL", what.UTF8String);
  if (!ok) failures++;
}

/// A w×h NV12 frame that stands upright turned clockwise by `rotation`: upright, the top-left quarter bright, the
/// rest gray, no color.
static CVPixelBufferRef frame(size_t w, size_t h, int rotation, OSType format) {
  CVPixelBufferRef px = NULL;
  NSDictionary* attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
  CVPixelBufferCreate(kCFAllocatorDefault, w, h, format, (__bridge CFDictionaryRef)attrs, &px);
  CVBufferSetAttachment(px, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                        kCVAttachmentMode_ShouldPropagate);
  BOOL side = rotation == 90 || rotation == 270;
  size_t uw = side ? h : w, uh = side ? w : h;
  CVPixelBufferLockBaseAddress(px, 0);
  uint8_t* y = CVPixelBufferGetBaseAddressOfPlane(px, 0);
  size_t ys = CVPixelBufferGetBytesPerRowOfPlane(px, 0);
  for (size_t by = 0; by < h; by++) {
    for (size_t bx = 0; bx < w; bx++) {
      size_t ux = bx, uy = by;
      if (rotation == 90) ux = h - 1 - by, uy = bx;
      if (rotation == 180) ux = w - 1 - bx, uy = h - 1 - by;
      if (rotation == 270) ux = by, uy = w - 1 - bx;
      y[by * ys + bx] = (ux < uw / 2 && uy < uh / 2) ? 235 : 60;
    }
  }
  uint8_t* c = CVPixelBufferGetBaseAddressOfPlane(px, 1);
  memset(c, 128, CVPixelBufferGetBytesPerRowOfPlane(px, 1) * CVPixelBufferGetHeightOfPlane(px, 1));
  CVPixelBufferUnlockBaseAddress(px, 0);
  return px;
}

/// The luma at (x, y) of `px` as it stands upright turned clockwise by `rotation`.
static int upright(CVPixelBufferRef px, int rotation, size_t x, size_t y) {
  size_t w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px);
  size_t bx = x, by = y;
  if (rotation == 90) bx = y, by = h - 1 - x;
  if (rotation == 180) bx = w - 1 - x, by = h - 1 - y;
  if (rotation == 270) bx = w - 1 - y, by = x;
  CVPixelBufferLockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
  const uint8_t* p = CVPixelBufferGetBaseAddressOfPlane(px, 0);
  int v = p[by * CVPixelBufferGetBytesPerRowOfPlane(px, 0) + bx];
  CVPixelBufferUnlockBaseAddress(px, kCVPixelBufferLock_ReadOnly);
  return v;
}

/// Whether `px`, upright at `rotation`, has its bright quarter top left inside `content` (x, y, w, h of the upright
/// picture) and black around it.
static BOOL standsRight(CVPixelBufferRef px, int rotation, CGRect content, int black, NSString** why) {
  size_t cx = content.origin.x, cy = content.origin.y, cw = content.size.width, ch = content.size.height;
  int tl = upright(px, rotation, cx + cw / 4, cy + ch / 4);
  int tr = upright(px, rotation, cx + 3 * cw / 4, cy + ch / 4);
  int bl = upright(px, rotation, cx + cw / 4, cy + 3 * ch / 4);
  int br = upright(px, rotation, cx + 3 * cw / 4, cy + 3 * ch / 4);
  BOOL ok = tl > 200 && tr >= 40 && tr <= 90 && bl >= 40 && bl <= 90 && br >= 40 && br <= 90;
  int side = cx > 0 ? upright(px, rotation, cx / 2, 320) : black;
  int top = cy > 0 ? upright(px, rotation, 240, cy / 2) : black;
  ok = ok && abs(side - black) <= 3 && abs(top - black) <= 3;
  *why = [NSString stringWithFormat:@"(%d %d / %d %d, margins %d %d)", tl, tr, bl, br, side, top];
  return ok;
}

int main(void) {
  @autoreleasepool {
    CIContext* ctx = AntennaFitContext();
    struct {
      const char* name;
      OSType format;
      int black;
    } formats[] = {
        {"video range", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 16},
        {"full range", kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 0},
    };
    // The recording starts in portrait: 640×480 frames upright at 90°, 480×640 upright
    const int first = 90;
    struct {
      const char* name;
      size_t w, h;
      int rotation;
      CGRect content;
    } phases[] = {
        {"as the first frame", 640, 480, 90, {{0, 0}, {480, 640}}},
        {"phone turned to landscape", 640, 480, 0, {{0, 140}, {480, 360}}},
        {"phone turned the other way", 640, 480, 180, {{0, 140}, {480, 360}}},
        {"phone upside down", 640, 480, 270, {{0, 0}, {480, 640}}},
        {"another camera's size", 1280, 720, 90, {{60, 0}, {360, 640}}},
    };
    for (size_t f = 0; f < 2; f++) {
      for (size_t i = 0; i < sizeof(phases) / sizeof(phases[0]); i++) {
        CVPixelBufferRef in = frame(phases[i].w, phases[i].h, phases[i].rotation, formats[f].format);
        CVPixelBufferRef out = AntennaFitPixelBuffer(in, (phases[i].rotation - first + 360) % 360, 640, 480, ctx);
        NSString* name = [NSString stringWithFormat:@"%s, %s", formats[f].name, phases[i].name];
        check(out != NULL && CVPixelBufferGetWidth(out) == 640 && CVPixelBufferGetHeight(out) == 480 &&
                  CVPixelBufferGetPixelFormatType(out) == formats[f].format,
              [NSString stringWithFormat:@"%@: 640x480 in the frame's format", name]);
        if (out != NULL) {
          NSString* why = nil;
          BOOL ok = standsRight(out, first, phases[i].content, formats[f].black, &why);
          check(ok, [NSString stringWithFormat:@"%@: upright, filling its part, black around %@", name, why]);
          CVPixelBufferRelease(out);
        }
        CVPixelBufferRelease(in);
      }
    }
    // Negative control: the landscape frame as it comes, read the first frame's way, is not upright
    CVPixelBufferRef raw = frame(640, 480, 0, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    NSString* why = nil;
    check(!standsRight(raw, first, CGRectMake(0, 140, 480, 360), 16, &why),
          [NSString stringWithFormat:@"negative control: a turned frame taken as it comes is caught %@", why]);
    CVPixelBufferRelease(raw);
  }
  printf("%s\n", failures == 0 ? "PASS recording fit" : "FAIL recording fit");
  return failures == 0 ? 0 : 1;
}
