// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; the same file is in the macOS tree); see
// AntennaRecordingSwitch.h. Checked on a Mac by tools/recording-compose-check.sh (tools/recording_switch_check.m).
#import "AntennaRecordingSwitch.h"

#include <string.h>

CVPixelBufferRef AntennaBlackPixelBuffer(size_t width, size_t height) {
  if (width == 0 || height == 0) return NULL;
  CVPixelBufferRef px = NULL;
  NSDictionary* attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
  if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                          (__bridge CFDictionaryRef)attrs, &px) != kCVReturnSuccess ||
      px == NULL) {
    return NULL;
  }
  if (CVPixelBufferLockBaseAddress(px, 0) != kCVReturnSuccess) {
    CVPixelBufferRelease(px);
    return NULL;
  }
  // Every row in full, padding too: a stride may be wider than the picture
  const uint8_t fill[2] = {16, 128};
  for (size_t plane = 0; plane < 2; plane++) {
    uint8_t* base = CVPixelBufferGetBaseAddressOfPlane(px, plane);
    if (base == NULL) continue;
    memset(base, fill[plane], CVPixelBufferGetBytesPerRowOfPlane(px, plane) * CVPixelBufferGetHeightOfPlane(px, plane));
  }
  CVPixelBufferUnlockBaseAddress(px, 0);
  return px;
}

AVAudioPCMBuffer* AntennaSilenceLike(AVAudioPCMBuffer* buffer) {
  AVAudioPCMBuffer* silent = [[AVAudioPCMBuffer alloc] initWithPCMFormat:buffer.format
                                                           frameCapacity:buffer.frameLength];
  if (silent == nil) return nil;
  silent.frameLength = buffer.frameLength;
  AudioBufferList* list = silent.mutableAudioBufferList;
  for (UInt32 i = 0; i < list->mNumberBuffers; i++) {
    if (list->mBuffers[i].mData != NULL) memset(list->mBuffers[i].mData, 0, list->mBuffers[i].mDataByteSize);
  }
  return silent;
}
