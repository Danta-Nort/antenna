// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; the same file is in the macOS tree). The
// composed video of a call recording (docs/proposals/RECORDING.md §4, D-176): the two sides' own full-quality tracks,
// aligned by the app (lib/state/recording_align.dart), side by side in one file that every participant composes the
// same way from the same inputs.
//
// Written with AVAssetReader and AVAssetWriter rather than an AVAssetExportSession preset: every preset re-encodes the
// sound at 44.1 kHz whatever the sources were, while both recorders capture 48 kHz (the rate WebRTC's audio processing
// runs at). Here the two microphones are mixed by AVAssetReaderAudioMixOutput straight into 48 kHz stereo and encoded
// once, and the picture keeps the same hardware path (the video composition renders on the GPU, the writer encodes in
// hardware).
#import "AntennaRecordingComposer.h"

#import <AVFoundation/AVFoundation.h>

static NSError* composerError(NSString* what) {
  return [NSError errorWithDomain:@"antenna.recorder" code:2 userInfo:@{NSLocalizedDescriptionKey : what}];
}

// The black line between the two halves of the composed video, in pixels.
static const CGFloat kDivider = 8;
// The composed sound: the recorders' own rate, stereo so players treat it as ordinary programme audio.
static const double kSampleRate = 48000;
static const int kChannels = 2;
static const int kAudioBitRate = 192000;
// The composed picture's frame rate: the recorders capture 30 frames a second.
static const int32_t kFps = 30;

@implementation AntennaRecordingComposer

+ (NSData*)pcmOf:(NSString*)path rate:(double)rate seconds:(double)secs {
  if (![path isKindOfClass:[NSString class]] || rate <= 0) return nil;
  AVURLAsset* asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
  AVAssetTrack* track = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
  if (track == nil) return nil;
  NSError* e = nil;
  AVAssetReader* reader = [AVAssetReader assetReaderWithAsset:asset error:&e];
  if (reader == nil) return nil;
  if (secs > 0) reader.timeRange = CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(secs, 600));
  NSDictionary* settings = @{
    AVFormatIDKey : @(kAudioFormatLinearPCM),
    AVSampleRateKey : @(rate),
    AVNumberOfChannelsKey : @1,
    AVLinearPCMBitDepthKey : @32,
    AVLinearPCMIsFloatKey : @YES,
    AVLinearPCMIsBigEndianKey : @NO,
    AVLinearPCMIsNonInterleaved : @NO,
  };
  AVAssetReaderTrackOutput* out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track
                                                                             outputSettings:settings];
  if (![reader canAddOutput:out]) return nil;
  [reader addOutput:out];
  if (![reader startReading]) return nil;
  NSMutableData* pcm = [NSMutableData data];
  CMSampleBufferRef sb;
  while ((sb = [out copyNextSampleBuffer]) != NULL) {
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t len = bb != NULL ? CMBlockBufferGetDataLength(bb) : 0;
    if (len > 0) {
      NSUInteger at = pcm.length;
      [pcm increaseLengthBy:len];
      CMBlockBufferCopyDataBytes(bb, 0, len, (uint8_t*)pcm.mutableBytes + at);
    }
    CFRelease(sb);
  }
  return pcm;
}

// The left side is the side that asked (the same layout on every device); the right one is moved by `deltaMs` (where
// it starts on the left one's timeline). Both sides start on the same consent, seconds apart: a shift beyond
// kMaxShiftMs (the app already bounds it to a minute, recording_align.dart) is refused rather than composed as hours of
// black.
static const double kMaxShiftMs = 120000;

+ (void)composeIn:(NSString*)dir
             left:(NSString*)leftPath
            right:(NSString*)rightPath
          deltaMs:(double)deltaMs
             done:(void (^)(NSString*, NSError*))done {
  if (![dir isKindOfClass:[NSString class]] || ![leftPath isKindOfClass:[NSString class]] ||
      ![rightPath isKindOfClass:[NSString class]] || !isfinite(deltaMs) || fabs(deltaMs) > kMaxShiftMs) {
    done(nil, composerError(@"no files"));
    return;
  }
  const CGSize render = CGSizeMake(1920, 1080);
  const CGFloat half = render.width / 2;
  AVMutableComposition* comp = [AVMutableComposition composition];
  NSMutableArray* layers = [NSMutableArray array];
  NSArray* sides = @[ leftPath, rightPath ];
  CMTime starts[2] = {
      deltaMs < 0 ? CMTimeMakeWithSeconds(-deltaMs / 1000.0, 48000) : kCMTimeZero,
      deltaMs > 0 ? CMTimeMakeWithSeconds(deltaMs / 1000.0, 48000) : kCMTimeZero,
  };
  for (NSUInteger i = 0; i < 2; i++) {
    AVURLAsset* asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:sides[i]] options:nil];
    CMTimeRange whole = CMTimeRangeMake(kCMTimeZero, asset.duration);
    AVAssetTrack* a = [[asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (a != nil) {
      AVMutableCompositionTrack* ct = [comp addMutableTrackWithMediaType:AVMediaTypeAudio
                                                       preferredTrackID:kCMPersistentTrackID_Invalid];
      if (![ct insertTimeRange:whole ofTrack:a atTime:starts[i] error:nil]) [comp removeTrack:ct];
    }
    AVAssetTrack* v = [[asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (v == nil) continue;
    AVMutableCompositionTrack* ct = [comp addMutableTrackWithMediaType:AVMediaTypeVideo
                                                     preferredTrackID:kCMPersistentTrackID_Invalid];
    if (![ct insertTimeRange:whole ofTrack:v atTime:starts[i] error:nil]) {
      [comp removeTrack:ct];
      continue;
    }
    // Fill the side's half (less the divider), as split-screen recordings do: its own rotation first, then scaled to
    // cover the half and centered, the overflow cropped in the track's own coordinates so it never spills into the
    // other half. A portrait phone picture keeps its middle, where the face is.
    CGFloat cellW = half - kDivider / 2;
    CGAffineTransform pref = v.preferredTransform;
    CGRect box = CGRectApplyAffineTransform(CGRectMake(0, 0, v.naturalSize.width, v.naturalSize.height), pref);
    CGAffineTransform upright = CGAffineTransformConcat(pref, CGAffineTransformMakeTranslation(-box.origin.x, -box.origin.y));
    CGFloat s = MAX(cellW / box.size.width, render.height / box.size.height);
    CGRect seen = CGRectMake((box.size.width - cellW / s) / 2, (box.size.height - render.height / s) / 2, cellW / s,
                             render.height / s);
    CGFloat dx = i * (half + kDivider / 2) - seen.origin.x * s;
    CGFloat dy = -seen.origin.y * s;
    CGAffineTransform t = CGAffineTransformConcat(upright, CGAffineTransformMakeScale(s, s));
    t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(dx, dy));
    AVMutableVideoCompositionLayerInstruction* li =
        [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:ct];
    [li setCropRectangle:CGRectApplyAffineTransform(seen, CGAffineTransformInvert(upright)) atTime:kCMTimeZero];
    [li setTransform:t atTime:kCMTimeZero];
    [layers addObject:li];
  }
  NSArray* videoTracks = [comp tracksWithMediaType:AVMediaTypeVideo];
  NSArray* audioTracks = [comp tracksWithMediaType:AVMediaTypeAudio];
  if (videoTracks.count == 0 && audioTracks.count == 0) {
    done(nil, composerError(@"no tracks"));
    return;
  }
  BOOL video = videoTracks.count > 0;
  NSString* name = video ? @"call.mov" : @"call.m4a";
  NSString* outPath = [dir stringByAppendingPathComponent:name];
  // Written under a hidden name and renamed when complete: the app takes a `call.mov` on disk as a finished video.
  NSString* partPath = [dir stringByAppendingPathComponent:[@".part-" stringByAppendingString:name]];
  NSFileManager* fm = [NSFileManager defaultManager];
  [fm removeItemAtPath:partPath error:nil];

  NSError* e = nil;
  AVAssetReader* reader = [AVAssetReader assetReaderWithAsset:comp error:&e];
  AVAssetWriter* writer =
      reader == nil ? nil
                    : [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:partPath]
                                               fileType:video ? AVFileTypeQuickTimeMovie : AVFileTypeAppleM4A
                                                  error:&e];
  if (writer == nil) {
    done(nil, e ?: composerError(@"no writer"));
    return;
  }
  NSMutableArray<NSArray*>* pumps = [NSMutableArray array];  // [output, input] pairs
  if (video) {
    NSDictionary* color = @{
      AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_709_2,
      AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
      AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
    };
    AVMutableVideoComposition* vc = [AVMutableVideoComposition videoComposition];
    vc.renderSize = render;
    vc.frameDuration = CMTimeMake(1, kFps);
    vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
    vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2;
    vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
    AVMutableVideoCompositionInstruction* ins = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    ins.timeRange = CMTimeRangeMake(kCMTimeZero, comp.duration);
    ins.layerInstructions = layers;
    vc.instructions = @[ ins ];
    AVAssetReaderVideoCompositionOutput* vo = [AVAssetReaderVideoCompositionOutput
        assetReaderVideoCompositionOutputWithVideoTracks:videoTracks
                                           videoSettings:@{
                                             (id)kCVPixelBufferPixelFormatTypeKey :
                                                 @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                                           }];
    vo.videoComposition = vc;
    vo.alwaysCopiesSampleData = NO;
    // The same choice and rate as the recorder's own track (AntennaLocalRecorder.m): HEVC where the device encodes it.
    BOOL hevc = [[AVAssetExportSession allExportPresets] containsObject:AVAssetExportPresetHEVCHighestQuality];
    double bitsPerPixel = hevc ? 0.11 : 0.16;
    NSMutableDictionary* props = [@{
      AVVideoAverageBitRateKey : @(render.width * render.height * kFps * bitsPerPixel),
      AVVideoExpectedSourceFrameRateKey : @(kFps),
    } mutableCopy];
    if (!hevc) props[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
    AVAssetWriterInput* vin = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                 outputSettings:@{
                                                                   AVVideoCodecKey : hevc ? AVVideoCodecTypeHEVC
                                                                                          : AVVideoCodecTypeH264,
                                                                   AVVideoWidthKey : @(render.width),
                                                                   AVVideoHeightKey : @(render.height),
                                                                   AVVideoColorPropertiesKey : color,
                                                                   AVVideoCompressionPropertiesKey : props,
                                                                 }];
    vin.expectsMediaDataInRealTime = NO;
    if (![reader canAddOutput:vo] || ![writer canAddInput:vin]) {
      done(nil, composerError(@"video settings refused"));
      return;
    }
    [reader addOutput:vo];
    [writer addInput:vin];
    [pumps addObject:@[ vo, vin ]];
  }
  if (audioTracks.count > 0) {
    AVAssetReaderAudioMixOutput* ao = [AVAssetReaderAudioMixOutput
        assetReaderAudioMixOutputWithAudioTracks:audioTracks
                                   audioSettings:@{
                                     AVFormatIDKey : @(kAudioFormatLinearPCM),
                                     AVSampleRateKey : @(kSampleRate),
                                     AVNumberOfChannelsKey : @(kChannels),
                                     AVLinearPCMBitDepthKey : @32,
                                     AVLinearPCMIsFloatKey : @YES,
                                     AVLinearPCMIsBigEndianKey : @NO,
                                     AVLinearPCMIsNonInterleaved : @NO,
                                   }];
    ao.alwaysCopiesSampleData = NO;
    AVAssetWriterInput* ain = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                                 outputSettings:@{
                                                                   AVFormatIDKey : @(kAudioFormatMPEG4AAC),
                                                                   AVSampleRateKey : @(kSampleRate),
                                                                   AVNumberOfChannelsKey : @(kChannels),
                                                                   AVEncoderBitRateKey : @(kAudioBitRate),
                                                                 }];
    ain.expectsMediaDataInRealTime = NO;
    if (![reader canAddOutput:ao] || ![writer canAddInput:ain]) {
      done(nil, composerError(@"audio settings refused"));
      return;
    }
    [reader addOutput:ao];
    [writer addInput:ain];
    [pumps addObject:@[ ao, ain ]];
  }
  if (![reader startReading] || ![writer startWriting]) {
    NSError* err = reader.error ?: writer.error;
    [reader cancelReading];
    [writer cancelWriting];
    [fm removeItemAtPath:partPath error:nil];
    done(nil, err ?: composerError(@"could not start"));
    return;
  }
  [writer startSessionAtSourceTime:kCMTimeZero];

  // One queue per input: AVFoundation asks each for data when its encoder can take more, and an interleaved file
  // needs both to advance together.
  dispatch_group_t group = dispatch_group_create();
  for (NSArray* pump in pumps) {
    AVAssetReaderOutput* output = pump[0];
    AVAssetWriterInput* input = pump[1];
    dispatch_group_enter(group);
    __block BOOL finished = NO;
    dispatch_queue_t q = dispatch_queue_create("antenna.recorder.compose", DISPATCH_QUEUE_SERIAL);
    [input requestMediaDataWhenReadyOnQueue:q
                                 usingBlock:^{
                                   if (finished) return;
                                   while (input.isReadyForMoreMediaData) {
                                     CMSampleBufferRef sb = [output copyNextSampleBuffer];
                                     BOOL ok = sb != NULL && [input appendSampleBuffer:sb];
                                     if (sb != NULL) CFRelease(sb);
                                     if (!ok) {
                                       finished = YES;
                                       [input markAsFinished];
                                       dispatch_group_leave(group);
                                       return;
                                     }
                                   }
                                 }];
  }
  dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    if (reader.status == AVAssetReaderStatusFailed || writer.status == AVAssetWriterStatusFailed) {
      NSError* err = writer.status == AVAssetWriterStatusFailed ? writer.error : reader.error;
      [reader cancelReading];
      [writer cancelWriting];
      [fm removeItemAtPath:partPath error:nil];
      done(nil, err ?: composerError(@"compose failed"));
      return;
    }
    [writer finishWritingWithCompletionHandler:^{
      NSError* moveErr = nil;
      if (writer.status != AVAssetWriterStatusCompleted) {
        [fm removeItemAtPath:partPath error:nil];
        done(nil, writer.error ?: composerError(@"compose failed"));
        return;
      }
      [fm removeItemAtPath:outPath error:nil];
      if (![fm moveItemAtPath:partPath toPath:outPath error:&moveErr]) {
        [fm removeItemAtPath:partPath error:nil];
        done(nil, moveErr);
        return;
      }
      done(outPath, nil);
    }];
  });
}

@end
