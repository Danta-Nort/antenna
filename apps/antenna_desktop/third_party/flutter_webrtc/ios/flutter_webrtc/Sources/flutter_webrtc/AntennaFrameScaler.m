// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc): see AntennaFrameScaler.h.
#import "AntennaFrameScaler.h"

#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>

/// One Core Image context for every renderer: Metal, no colour management (the frame's YCbCr is turned into RGB by
/// its own matrix, as libyuv did before), no cached intermediates (every frame is new).
static CIContext* AntennaScalerContext(void) {
  static CIContext* context;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSDictionary* options = @{
      kCIContextWorkingColorSpace : [NSNull null],
      kCIContextOutputColorSpace : [NSNull null],
      kCIContextCacheIntermediates : @NO,
    };
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    context = device ? [CIContext contextWithMTLDevice:device options:options] : [CIContext contextWithOptions:options];
  });
  return context;
}

/// The orientation that turns a frame upright: WebRTC's rotation is the clockwise turn the frame needs.
static CGImagePropertyOrientation AntennaOrientation(RTCVideoRotation rotation) {
  switch (rotation) {
    case RTCVideoRotation_90:
      return kCGImagePropertyOrientationRight;
    case RTCVideoRotation_180:
      return kCGImagePropertyOrientationDown;
    case RTCVideoRotation_270:
      return kCGImagePropertyOrientationLeft;
    default:
      return kCGImagePropertyOrientationUp;
  }
}

@implementation AntennaFrameScaler

+ (int)targetLongSide {
  return 1920;
}

+ (CGSize)outputSizeFor:(CGSize)size {
  CGFloat longSide = MAX(size.width, size.height);
  if (longSide <= 0 || longSide >= [self targetLongSide]) return size;
  CGFloat scale = [self targetLongSide] / longSide;
  int w = (int)lround(size.width * scale / 2) * 2;
  int h = (int)lround(size.height * scale / 2) * 2;
  return CGSizeMake(w, h);
}

- (BOOL)drawFrame:(RTCVideoFrame*)frame into:(CVPixelBufferRef)output {
  if (![frame.buffer isKindOfClass:[RTCCVPixelBuffer class]]) return NO;
  RTCCVPixelBuffer* buffer = (RTCCVPixelBuffer*)frame.buffer;
  CVPixelBufferRef pixels = buffer.pixelBuffer;
  BOOL whole = buffer.cropX == 0 && buffer.cropY == 0 &&
               buffer.cropWidth == (int)CVPixelBufferGetWidth(pixels) &&
               buffer.cropHeight == (int)CVPixelBufferGetHeight(pixels) && buffer.width == buffer.cropWidth &&
               buffer.height == buffer.cropHeight;
  if (!whole) return NO;
  CIImage* image = [CIImage imageWithCVPixelBuffer:pixels];
  image = [image imageByApplyingCGOrientation:AntennaOrientation(frame.rotation)];
  [self draw:image into:output];
  return YES;
}

- (void)drawUpright:(CVPixelBufferRef)source into:(CVPixelBufferRef)output {
  [self draw:[CIImage imageWithCVPixelBuffer:source] into:output];
}

- (void)draw:(CIImage*)image into:(CVPixelBufferRef)output {
  CGRect extent = image.extent;
  image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
  CGFloat width = CVPixelBufferGetWidth(output);
  CGFloat height = CVPixelBufferGetHeight(output);
  CGRect bounds = CGRectMake(0, 0, width, height);
  CGFloat sx = width / extent.size.width;
  CGFloat sy = height / extent.size.height;
  if (fabs(sx - 1) > 0.001 || fabs(sy - 1) > 0.001) {
    CIFilter* lanczos = [CIFilter filterWithName:@"CILanczosScaleTransform"];
    // Clamped, so the filter's edge taps read the border pixels instead of transparent black.
    [lanczos setValue:[image imageByClampingToExtent] forKey:kCIInputImageKey];
    [lanczos setValue:@(sy) forKey:kCIInputScaleKey];
    [lanczos setValue:@(sx / sy) forKey:kCIInputAspectRatioKey];
    image = lanczos.outputImage;
  }
  [AntennaScalerContext() render:[image imageByCroppingToRect:bounds]
                 toCVPixelBuffer:output
                          bounds:bounds
                      colorSpace:nil];
}

@end
