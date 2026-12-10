// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc; the same file is in the macOS tree). The
// `antenna/recorder` channel of lib/host/call_recorder.dart: this device records only itself, during a call, while
// Antenna's daemon says everyone agreed (PROTOCOL §26.8, D-176), at the quality the hardware captures rather than the
// call's bitrate:
// - video: a processor on the local camera track's capture path (VideoProcessingAdapter, between the camera and the
//   video source) gets every captured frame: RTCCameraVideoCapturer's pixel buffers at the capture size with their
//   capture time (`timeStampNs`, the sample buffer's presentation time on the host clock), before WebRTC's adapter
//   drops or scales anything for a weak network, so the recording keeps the camera's full frame rate and size when
//   the live picture degrades (a renderer on the track sits after that adapter; it is the fallback when a track has
//   no capture path); black frames of the camera's size while the camera is off (AntennaRecordingSwitch.h);
//   written with AVAssetWriter as HEVC where the device encodes it (AVAssetExportPresetHEVCHighestQuality is offered),
//   otherwise H.264 High, into `mine/video.mov` together with the microphone;
// - audio: the microphone after WebRTC's echo cancellation and noise suppression, through the plugin's local audio
//   renderer (AudioManager.addLocalAudioRenderer: the capture post-processing tap of the audio processing module, 10 ms
//   buffers), as 48 kHz AAC; `mine/audio.m4a` in a voice-only recording; silence while the microphone is muted;
// - `mine/timing.json`: the device's wall clock and host clock at the start, every video frame's capture time and
//   the first audio buffer's arrival, and the daemon's clock sample of the call (`clock_in_ms`), for alignment.
// Files are created with Data Protection "complete" on iOS and never touch the photo library.
// Also served here: the microphone as PCM for alignment and the side-by-side composition (both in
// AntennaRecordingComposer.m), and the share sheet.
#import "AntennaLocalRecorder.h"
#import "AntennaRecordingComposer.h"
#import "AntennaRecordingFit.h"
#import "AntennaRecordingSwitch.h"

#import <AVFoundation/AVFoundation.h>
#import <WebRTC/WebRTC.h>
#include <mach/mach_time.h>

#import "AudioManager.h"
#import "FlutterRTCFrameCapturer.h"
#import "FlutterWebRTCPlugin.h"
#import "LocalAudioTrack.h"
#import "LocalVideoTrack.h"

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#else
#import <AppKit/AppKit.h>
#endif

@interface AntennaLocalRecorder () <RTCVideoRenderer, RTCAudioRenderer, ExternalVideoProcessingDelegate>
@end

@implementation AntennaLocalRecorder {
  __weak FlutterWebRTCPlugin* _plugin;
  FlutterMethodChannel* _channel;
  dispatch_queue_t _queue;
  AVAssetWriter* _writer;
  AVAssetWriterInput* _videoIn;
  AVAssetWriterInput* _audioIn;
  BOOL _video;
  BOOL _started;
  BOOL _stopping;
  BOOL _failed;
  NSString* _dir;
  RTCVideoTrack* _track;
  id _localVideo;
  // The call's microphone tracks, read on the audio thread: set before the tap is added, never changed while it is
  NSArray<RTCAudioTrack*>* _microphones;
  // A black frame of the camera's size, on the recorder's queue only
  CVPixelBufferRef _black;
  // The picture track's one size and orientation, from its first frame (AntennaRecordingFit.h); on the queue only
  size_t _width;
  size_t _height;
  RTCVideoRotation _rotation;
  CIContext* _fit;
  BOOL _tapped;
  int64_t _startHostNs;
  int64_t _startWallMs;
  int64_t _firstAudioNs;
  int64_t _sessionNs;
  NSMutableArray<NSNumber*>* _frames;
  double _audioRate;
}

static AntennaLocalRecorder* sRecorder;

+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger>*)messenger plugin:(FlutterWebRTCPlugin*)plugin {
  AntennaLocalRecorder* r = [[AntennaLocalRecorder alloc] init];
  r->_plugin = plugin;
  r->_queue = dispatch_queue_create("antenna.recorder", DISPATCH_QUEUE_SERIAL);
  r->_channel = [FlutterMethodChannel methodChannelWithName:@"antenna/recorder" binaryMessenger:messenger];
  __weak AntennaLocalRecorder* weak = r;
  [r->_channel setMethodCallHandler:^(FlutterMethodCall* call, FlutterResult result) {
    [weak handle:call result:result];
  }];
#if TARGET_OS_IPHONE
  [[NSNotificationCenter defaultCenter] addObserver:r
                                           selector:@selector(screenChanged:)
                                               name:UIScreenCapturedDidChangeNotification
                                             object:nil];
#endif
  sRecorder = r;
}

static int64_t hostNowNs(void) {
  static mach_timebase_info_data_t tb;
  if (tb.denom == 0) mach_timebase_info(&tb);
  return (int64_t)(mach_absolute_time() * tb.numer / tb.denom);
}

// Mute and camera off switch a track off (webrtc_call.dart); a track that is gone counts as off.
static BOOL trackOn(RTCMediaStreamTrack* _Nullable t) {
  return t != nil && t.isEnabled && t.readyState == RTCMediaStreamTrackStateLive;
}

static NSError* recorderError(NSString* what) {
  return [NSError errorWithDomain:@"antenna.recorder" code:1 userInfo:@{NSLocalizedDescriptionKey : what}];
}

static void protect(NSString* path) {
#if TARGET_OS_IPHONE
  [[NSFileManager defaultManager] setAttributes:@{NSFileProtectionKey : NSFileProtectionComplete}
                                   ofItemAtPath:path
                                          error:nil];
#endif
}

- (void)handle:(FlutterMethodCall*)call result:(FlutterResult)result {
  NSDictionary* a = [call.arguments isKindOfClass:[NSDictionary class]] ? call.arguments : @{};
  if ([call.method isEqualToString:@"freeBytes"]) {
    result([self freeBytes]);
  } else if ([call.method isEqualToString:@"start"]) {
    NSError* e = [self startIn:a[@"dir"] video:[a[@"video"] boolValue]];
    result(e == nil ? nil : [FlutterError errorWithCode:@"start" message:e.localizedDescription details:nil]);
  } else if ([call.method isEqualToString:@"stop"]) {
    [self stopWithClock:a[@"clockInMs"] done:^{
      result(nil);
    }];
  } else if ([call.method isEqualToString:@"screenCaptured"]) {
#if TARGET_OS_IPHONE
    result(@(UIScreen.mainScreen.isCaptured));
#else
    result(@NO);
#endif
  } else if ([call.method isEqualToString:@"pcm"]) {
    NSString* path = a[@"path"];
    double rate = [a[@"rate"] doubleValue];
    double secs = [a[@"seconds"] doubleValue];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      NSData* d = [AntennaRecordingComposer pcmOf:path rate:rate seconds:secs];
      dispatch_async(dispatch_get_main_queue(), ^{
        result(d == nil ? nil : [FlutterStandardTypedData typedDataWithFloat32:d]);
      });
    });
  } else if ([call.method isEqualToString:@"compose"]) {
    [AntennaRecordingComposer composeIn:a[@"dir"]
                                   left:a[@"left"]
                                  right:a[@"right"]
                                deltaMs:[a[@"deltaMs"] doubleValue]
                                   done:^(NSString* out, NSError* err) {
                                     if (out != nil) protect(out);
                                     dispatch_async(dispatch_get_main_queue(), ^{
                                       if (out != nil) {
                                         result(out);
                                       } else {
                                         result([FlutterError errorWithCode:@"compose"
                                                                    message:err.localizedDescription
                                                                    details:nil]);
                                       }
                                     });
                                   }];
  } else if ([call.method isEqualToString:@"share"]) {
    [self share:a[@"paths"]];
    result(nil);
  } else {
    result(FlutterMethodNotImplemented);
  }
}

#pragma mark Free space

- (NSNumber*)freeBytes {
  NSURL* support = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                           inDomains:NSUserDomainMask] firstObject];
  if (support == nil) return nil;
  NSError* e = nil;
  NSDictionary* v = [support resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityForImportantUsageKey ] error:&e];
  return v[NSURLVolumeAvailableCapacityForImportantUsageKey];
}

#pragma mark Recording

- (NSError*)startIn:(NSString*)dir video:(BOOL)video {
  if (_writer != nil) return recorderError(@"already recording");
  if (![dir isKindOfClass:[NSString class]]) return recorderError(@"no folder");
  NSString* mine = [dir stringByAppendingPathComponent:@"mine"];
  [[NSFileManager defaultManager] createDirectoryAtPath:mine withIntermediateDirectories:YES attributes:nil error:nil];
  // New files take the folder's protection class
  protect(dir);
  protect(mine);
  protect([dir stringByAppendingPathComponent:@"theirs"]);
  FlutterWebRTCPlugin* plugin = _plugin;
  if (video) {
    for (id<LocalTrack> t in plugin.localTracks.allValues) {
      if ([t isKindOfClass:[LocalVideoTrack class]]) {
        _localVideo = t;
        _track = ((LocalVideoTrack*)t).videoTrack;
        break;
      }
    }
    if (_track == nil) return recorderError(@"no camera track");
  }
  NSString* name = video ? @"video.mov" : @"audio.m4a";
  NSURL* url = [NSURL fileURLWithPath:[mine stringByAppendingPathComponent:name]];
  [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
  NSError* e = nil;
  _writer = [[AVAssetWriter alloc] initWithURL:url
                                      fileType:(video ? AVFileTypeQuickTimeMovie : AVFileTypeAppleM4A)
                                         error:&e];
  if (_writer == nil) return e ?: recorderError(@"no writer");
  _dir = dir;
  _video = video;
  _started = NO;
  _stopping = NO;
  _failed = NO;
  _frames = [NSMutableArray array];
  _firstAudioNs = -1;
  _startHostNs = hostNowNs();
  _startWallMs = (int64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);
  _audioIn = nil;
  _videoIn = nil;
  NSMutableArray<RTCAudioTrack*>* microphones = [NSMutableArray array];
  for (id<LocalTrack> t in plugin.localTracks.allValues) {
    if ([t isKindOfClass:[LocalAudioTrack class]]) [microphones addObject:((LocalAudioTrack*)t).audioTrack];
  }
  _microphones = microphones;
  if (video) {
    // The video input is made on the first frame, at its size
    _tapped = ((LocalVideoTrack*)_localVideo).processing != nil;
    if (_tapped) {
      [_localVideo addProcessing:self];
    } else {
      [_localVideo addRenderer:self];
    }
  }
  [[AudioManager sharedInstance] addLocalAudioRenderer:self];
  return nil;
}

- (void)setSize:(CGSize)size {
}

// The capture path: every frame the camera delivers, passed on unchanged.
- (RTCVideoFrame*)onFrame:(RTCVideoFrame*)frame {
  [self renderFrame:frame];
  return frame;
}

- (void)renderFrame:(nullable RTCVideoFrame*)frame {
  if (frame == nil) return;
  if (!trackOn(_track)) {
    // The camera is off: black in its place, at the camera's size and time
    int w = frame.width, h = frame.height;
    int64_t ns = frame.timeStampNs;
    RTCVideoRotation rot = frame.rotation;
    dispatch_async(_queue, ^{
      [self writeBlackOfWidth:w height:h at:ns rotation:rot];
    });
    return;
  }
  id<RTCVideoFrameBuffer> buffer = frame.buffer;
  CVPixelBufferRef px;
  if ([buffer isKindOfClass:[RTCCVPixelBuffer class]]) {
    px = CVPixelBufferRetain(((RTCCVPixelBuffer*)buffer).pixelBuffer);
  } else {
    px = [FlutterRTCFrameCapturer convertToCVPixelBuffer:frame];
  }
  if (px == NULL) return;
  int64_t ns = frame.timeStampNs;
  RTCVideoRotation rot = frame.rotation;
  dispatch_async(_queue, ^{
    [self writeFrame:px at:ns rotation:rot];
    CVPixelBufferRelease(px);
  });
}

- (void)writeBlackOfWidth:(int)w height:(int)h at:(int64_t)ns rotation:(RTCVideoRotation)rot {
  if (_writer == nil || _stopping || w <= 0 || h <= 0) return;
  if (_videoIn != nil) {
    // Black of the track's own size and orientation: nothing to turn or fit
    w = (int)_width;
    h = (int)_height;
    rot = _rotation;
  }
  if (_black == NULL || CVPixelBufferGetWidth(_black) != (size_t)w || CVPixelBufferGetHeight(_black) != (size_t)h) {
    if (_black != NULL) CVPixelBufferRelease(_black);
    _black = AntennaBlackPixelBuffer((size_t)w, (size_t)h);
  }
  if (_black != NULL) [self writeFrame:_black at:ns rotation:rot];
}

- (void)writeFrame:(CVPixelBufferRef)px at:(int64_t)ns rotation:(RTCVideoRotation)rot {
  if (_writer == nil || _stopping) return;
  if (_videoIn == nil) {
    size_t w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px);
    BOOL hevc = [[AVAssetExportSession allExportPresets] containsObject:AVAssetExportPresetHEVCHighestQuality];
    // About 4 GB an hour at 1080p30 (RECORDING §2), H.264 a half more for the same picture
    double bitsPerPixel = hevc ? 0.11 : 0.16;
    NSDictionary* settings = @{
      AVVideoCodecKey : hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
      AVVideoWidthKey : @(w),
      AVVideoHeightKey : @(h),
      AVVideoCompressionPropertiesKey : @{
        AVVideoAverageBitRateKey : @((double)w * h * 30.0 * bitsPerPixel),
        AVVideoExpectedSourceFrameRateKey : @30,
      },
    };
    AVAssetWriterInput* vin = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                 outputSettings:settings];
    vin.expectsMediaDataInRealTime = YES;
    switch (rot) {
      case RTCVideoRotation_90:
        vin.transform = CGAffineTransformMakeRotation(M_PI_2);
        break;
      case RTCVideoRotation_180:
        vin.transform = CGAffineTransformMakeRotation(M_PI);
        break;
      case RTCVideoRotation_270:
        vin.transform = CGAffineTransformMakeRotation(-M_PI_2);
        break;
      default:
        break;
    }
    if (![_writer canAddInput:vin]) return;
    [_writer addInput:vin];
    _videoIn = vin;
    _width = w;
    _height = h;
    _rotation = rot;
    [self addAudioInput];
    if (![_writer startWriting]) {
      [self reportIfFailed];
      return;
    }
    _sessionNs = ns;
    [_writer startSessionAtSourceTime:CMTimeMake(ns, 1000000000)];
    _started = YES;
  }
  if (!_started || !_videoIn.readyForMoreMediaData) return;
  if (rot == _rotation && CVPixelBufferGetWidth(px) == _width && CVPixelBufferGetHeight(px) == _height) {
    [self appendFrame:px at:ns];
    return;
  }
  // The phone turned or the camera changed: turned and fitted to the track's first frame
  if (_fit == nil) _fit = AntennaFitContext();
  CVPixelBufferRef fitted = AntennaFitPixelBuffer(px, ((int)rot - (int)_rotation + 360) % 360, _width, _height, _fit);
  if (fitted == NULL) return;
  [self appendFrame:fitted at:ns];
  CVPixelBufferRelease(fitted);
}

- (void)appendFrame:(CVPixelBufferRef)px at:(int64_t)ns {
  CMVideoFormatDescriptionRef fmt = NULL;
  if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, px, &fmt) != noErr) return;
  CMSampleTimingInfo t = {kCMTimeInvalid, CMTimeMake(ns, 1000000000), kCMTimeInvalid};
  CMSampleBufferRef sb = NULL;
  if (CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, px, fmt, &t, &sb) == noErr && sb != NULL) {
    if ([_videoIn appendSampleBuffer:sb]) {
      [_frames addObject:@((ns - _sessionNs) / 1000)];
    } else {
      [self reportIfFailed];
    }
    CFRelease(sb);
  }
  CFRelease(fmt);
}

- (void)addAudioInput {
  if (_audioIn != nil) return;
  AudioChannelLayout acl = {0};
  acl.mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
  NSDictionary* settings = @{
    AVFormatIDKey : @(kAudioFormatMPEG4AAC),
    AVNumberOfChannelsKey : @1,
    AVSampleRateKey : @48000.0,
    AVEncoderBitRateKey : @128000,
    AVChannelLayoutKey : [NSData dataWithBytes:&acl length:sizeof(acl)],
  };
  AVAssetWriterInput* ain = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:settings];
  ain.expectsMediaDataInRealTime = YES;
  if ([_writer canAddInput:ain]) {
    [_writer addInput:ain];
    _audioIn = ain;
  }
}

// The capture post-processing tap: 10 ms of the microphone after WebRTC's processing, without a timestamp of its own.
// It is stamped with the host clock on arrival less its own length (the tap runs right after capture).
- (void)renderPCMBuffer:(AVAudioPCMBuffer*)buffer {
  if (buffer == nil || buffer.frameLength == 0) return;
  BOOL on = NO;
  for (RTCAudioTrack* t in _microphones) on = on || trackOn(t);
  if (!on) {
    // Muted (or no microphone track to ask): silence of the same length keeps the timeline; the buffer itself is
    // the audio module's and stays as it is
    buffer = AntennaSilenceLike(buffer);
    if (buffer == nil) return;
  }
  double rate = buffer.format.sampleRate;
  int64_t ns = hostNowNs() - (int64_t)((double)buffer.frameLength / rate * 1e9);
  AVAudioFormat* fmt = buffer.format;
  CMFormatDescriptionRef desc = NULL;
  if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, fmt.streamDescription, 0, NULL, 0, NULL, NULL, &desc) !=
      noErr) {
    return;
  }
  CMSampleTimingInfo t = {CMTimeMake(1, (int32_t)rate), CMTimeMake(ns, 1000000000), kCMTimeInvalid};
  CMSampleBufferRef sb = NULL;
  OSStatus s = CMSampleBufferCreate(kCFAllocatorDefault, NULL, false, NULL, NULL, desc, buffer.frameLength, 1, &t, 0,
                                    NULL, &sb);
  if (s == noErr && sb != NULL) {
    s = CMSampleBufferSetDataBufferFromAudioBufferList(sb, kCFAllocatorDefault, kCFAllocatorDefault, 0,
                                                       buffer.audioBufferList);
  }
  CFRelease(desc);
  if (s != noErr || sb == NULL) {
    if (sb != NULL) CFRelease(sb);
    return;
  }
  dispatch_async(_queue, ^{
    [self writeAudio:sb at:ns rate:rate];
    CFRelease(sb);
  });
}

- (void)writeAudio:(CMSampleBufferRef)sb at:(int64_t)ns rate:(double)rate {
  if (_writer == nil || _stopping) return;
  if (!_video && !_started) {
    [self addAudioInput];
    if (![_writer startWriting]) {
      [self reportIfFailed];
      return;
    }
    _sessionNs = ns;
    [_writer startSessionAtSourceTime:CMTimeMake(ns, 1000000000)];
    _started = YES;
  }
  if (!_started || ns < _sessionNs || _audioIn == nil || !_audioIn.readyForMoreMediaData) return;
  if (_firstAudioNs < 0) {
    _firstAudioNs = ns;
    _audioRate = rate;
  }
  if (![_audioIn appendSampleBuffer:sb]) [self reportIfFailed];
}

// The writer gave up in the middle (storage full, an encoder error): said to the app once, which stops the recording
// for everyone (lib/state/recording.dart). Runs on the recorder's queue.
- (void)reportIfFailed {
  if (_failed || _writer == nil || _writer.status != AVAssetWriterStatusFailed) return;
  _failed = YES;
  FlutterMethodChannel* channel = _channel;
  dispatch_async(dispatch_get_main_queue(), ^{
    [channel invokeMethod:@"failed" arguments:nil];
  });
}

- (void)stopWithClock:(NSNumber*)clockInMs done:(void (^)(void))done {
  if (_writer == nil) {
    done();
    return;
  }
  if (_localVideo != nil) {
    if (_tapped) {
      [_localVideo removeProcessing:self];
    } else {
      [_localVideo removeRenderer:self];
    }
  }
  [[AudioManager sharedInstance] removeLocalAudioRenderer:self];
  dispatch_async(_queue, ^{
    self->_stopping = YES;
    AVAssetWriter* w = self->_writer;
    NSString* dir = self->_dir;
    NSDictionary* timing = @{
      @"v" : @1,
      @"start_wall_ms" : @(self->_startWallMs + (self->_started ? (self->_sessionNs - self->_startHostNs) / 1000000 : 0)),
      @"session_host_ns" : @(self->_sessionNs),
      @"frames_us" : self->_frames ?: @[],
      @"audio_first_us" : @(self->_firstAudioNs >= 0 ? (self->_firstAudioNs - self->_sessionNs) / 1000 : -1),
      @"audio_rate" : @(self->_audioRate),
      @"audio_stamp" : @"arrival",
      @"clock_in_ms" : clockInMs ?: [NSNull null],
    };
    self->_writer = nil;
    self->_track = nil;
    self->_fit = nil;
    self->_localVideo = nil;
    if (self->_black != NULL) {
      CVPixelBufferRelease(self->_black);
      self->_black = NULL;
    }
    void (^finish)(void) = ^{
      NSString* mine = [dir stringByAppendingPathComponent:@"mine"];
      NSData* json = [NSJSONSerialization dataWithJSONObject:timing options:0 error:nil];
      NSString* tp = [mine stringByAppendingPathComponent:@"timing.json"];
      [json writeToFile:tp atomically:YES];
      protect(tp);
      protect(w.outputURL.path);
      dispatch_async(dispatch_get_main_queue(), done);
    };
    if (!self->_started) {
      [w cancelWriting];
      finish();
      return;
    }
    [self->_videoIn markAsFinished];
    [self->_audioIn markAsFinished];
    [w finishWritingWithCompletionHandler:finish];
  });
}

#pragma mark Screen capture

#if TARGET_OS_IPHONE
- (void)screenChanged:(NSNotification*)n {
  [_channel invokeMethod:@"screen" arguments:@{@"captured" : @(UIScreen.mainScreen.isCaptured)}];
}
#endif

#pragma mark Share

- (void)share:(NSArray*)paths {
  if (![paths isKindOfClass:[NSArray class]]) return;
  NSMutableArray<NSURL*>* urls = [NSMutableArray array];
  for (id p in paths) {
    if ([p isKindOfClass:[NSString class]]) [urls addObject:[NSURL fileURLWithPath:p]];
  }
  if (urls.count == 0) return;
#if TARGET_OS_IPHONE
  UIViewController* root = nil;
  for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    for (UIWindow* w in ((UIWindowScene*)scene).windows) {
      if (w.isKeyWindow) root = w.rootViewController;
    }
  }
  if (root == nil) return;
  while (root.presentedViewController != nil) root = root.presentedViewController;
  UIActivityViewController* vc = [[UIActivityViewController alloc] initWithActivityItems:urls applicationActivities:nil];
  vc.popoverPresentationController.sourceView = root.view;
  [root presentViewController:vc animated:YES completion:nil];
#else
  [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:urls];
#endif
}

@end
