// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; the same file is in the macOS tree); see
// AntennaRecordingFit.h. Checked on a Mac by tools/recording-compose-check.sh (tools/recording_fit_check.m).
#import "AntennaRecordingFit.h"

CIContext* AntennaFitContext(void) {
  return [CIContext contextWithOptions:@{
    kCIContextWorkingColorSpace : [NSNull null],
    kCIContextOutputColorSpace : [NSNull null],
  }];
}

CVPixelBufferRef AntennaFitPixelBuffer(CVPixelBufferRef source, int turn, size_t width, size_t height,
                                       CIContext* context) {
  if (width == 0 || height == 0 || turn % 90 != 0) return NULL;
  CIImage* img = [CIImage imageWithCVPixelBuffer:source];
  if (img == nil) return NULL;
  // Clockwise as the picture is seen: CoreImage's y axis points up, so a negative angle
  if (((turn % 360) + 360) % 360 != 0) {
    img = [img imageByApplyingTransform:CGAffineTransformMakeRotation(-turn * M_PI / 180.0)];
  }
  CGRect e = CGRectIntegral(img.extent);
  img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-e.origin.x, -e.origin.y)];
  double scale = MIN((double)width / e.size.width, (double)height / e.size.height);
  img = [img imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
  double fw = e.size.width * scale, fh = e.size.height * scale;
  img = [img
      imageByApplyingTransform:CGAffineTransformMakeTranslation(floor((width - fw) / 2), floor((height - fh) / 2))];
  CGRect canvas = CGRectMake(0, 0, width, height);
  CIImage* black = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0]] imageByCroppingToRect:canvas];
  img = [[img imageByCompositingOverImage:black] imageByCroppingToRect:canvas];

  CVPixelBufferRef out = NULL;
  NSDictionary* attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
  if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, CVPixelBufferGetPixelFormatType(source),
                          (__bridge CFDictionaryRef)attrs, &out) != kCVReturnSuccess ||
      out == NULL) {
    return NULL;
  }
  // The source's color attachments (its YCbCr matrix, range), so the values are written as they were read
  CVBufferPropagateAttachments(source, out);
  [context render:img toCVPixelBuffer:out bounds:canvas colorSpace:nil];
  return out;
}
