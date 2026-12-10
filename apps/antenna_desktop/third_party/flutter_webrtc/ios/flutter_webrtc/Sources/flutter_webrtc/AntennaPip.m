// SPDX-License-Identifier: AGPL-3.0-only
// Antenna's addition to the vendored plugin (not upstream flutter_webrtc), iOS only. The `antenna/pip` channel of
// lib/host/call_pip.dart (Antenna CALLS.md §2.12):
// - Picture in Picture for a video call, as FaceTime and WhatsApp do: an AVPictureInPictureController with an
//   AVPictureInPictureVideoCallViewController (iOS 15+) over the app's view, started by the system when the app goes
//   to the background (`canStartPictureInPictureAutomaticallyFromInline`). It shows the contact's video: a renderer on
//   their remote track turns every decoded frame into a sample buffer for an AVSampleBufferDisplayLayer, which keeps
//   drawing in the background (a Metal view does not: the GPU refuses work from a background app). Back in the app
//   the window goes (the call screen shows the picture again), and it opens again on the next trip to the background.
// - The camera in the background: AVCaptureSession's multitasking camera access, which iOS gives an app linked against
//   iOS 18 or later that has `voip` in its background modes (no entitlement since then). Where it is not there, the
//   capture session is interrupted in the background; the channel says so (`cameraPaused`), so the contact sees this
//   side's picture and "paused" rather than a frozen frame.
#import "AntennaPip.h"

#if TARGET_OS_IPHONE
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <UIKit/UIKit.h>
#import <WebRTC/WebRTC.h>

#import "FlutterRTCPeerConnection.h"
#import "FlutterWebRTCPlugin.h"

/// One decoded frame as an NV12 pixel buffer (video range), for a frame that is not one already (a software decoder's
/// I420). Returns a retained buffer or NULL.
static CVPixelBufferRef antennaNV12(id<RTCI420Buffer> i420) {
  const int w = i420.width;
  const int h = i420.height;
  CVPixelBufferRef pb = NULL;
  NSDictionary* attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
  if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                          (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess) {
    return NULL;
  }
  CVPixelBufferLockBaseAddress(pb, 0);
  uint8_t* y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  const size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  for (int r = 0; r < h; r++) memcpy(y + r * ys, i420.dataY + r * i420.strideY, (size_t)w);
  uint8_t* uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
  const size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  const int cw = i420.chromaWidth;
  const int ch = i420.chromaHeight;
  for (int r = 0; r < ch; r++) {
    uint8_t* d = uv + r * uvs;
    const uint8_t* u = i420.dataU + r * i420.strideU;
    const uint8_t* v = i420.dataV + r * i420.strideV;
    for (int c = 0; c < cw; c++) {
      d[2 * c] = u[c];
      d[2 * c + 1] = v[c];
    }
  }
  CVPixelBufferUnlockBaseAddress(pb, 0);
  return pb;
}

/// A sample buffer shown at once, for the display layer. Returns a retained buffer or NULL.
static CMSampleBufferRef antennaSample(CVPixelBufferRef pb) {
  CMVideoFormatDescriptionRef fmt = NULL;
  if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fmt) != noErr) return NULL;
  CMSampleTimingInfo timing = {kCMTimeInvalid, CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid};
  CMSampleBufferRef sb = NULL;
  OSStatus st = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pb, fmt, &timing, &sb);
  CFRelease(fmt);
  if (st != noErr) return NULL;
  CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, YES);
  if (atts != NULL && CFArrayGetCount(atts) > 0) {
    CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
    CFDictionarySetValue(d, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
  }
  return sb;
}

/// The contact's video for the Picture in Picture window: a renderer of their remote track drawing into an
/// AVSampleBufferDisplayLayer, turned by the frame's rotation and filling the window.
@interface AntennaPipView : UIView <RTCVideoRenderer>
@property(nonatomic, copy, nullable) void (^onSize)(CGSize size);
@end

@implementation AntennaPipView {
  AVSampleBufferDisplayLayer* _display;
  RTCVideoRotation _rotation;
  CGSize _frameSize;
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    self.backgroundColor = UIColor.blackColor;
    _display = [AVSampleBufferDisplayLayer layer];
    _display.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [self.layer addSublayer:_display];
    _rotation = RTCVideoRotation_0;
  }
  return self;
}

- (void)layoutSubviews {
  [super layoutSubviews];
  const CGRect b = self.bounds;
  const BOOL side = _rotation == RTCVideoRotation_90 || _rotation == RTCVideoRotation_270;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  _display.bounds = side ? CGRectMake(0, 0, b.size.height, b.size.width) : CGRectMake(0, 0, b.size.width, b.size.height);
  _display.position = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
  const CGFloat a = _rotation == RTCVideoRotation_90    ? M_PI_2
                    : _rotation == RTCVideoRotation_180 ? M_PI
                    : _rotation == RTCVideoRotation_270 ? -M_PI_2
                                                        : 0;
  _display.affineTransform = CGAffineTransformMakeRotation(a);
  [CATransaction commit];
}

- (void)setSize:(CGSize)size {
}

- (void)renderFrame:(nullable RTCVideoFrame*)frame {
  if (frame == nil) return;
  CVPixelBufferRef pb = NULL;
  if ([frame.buffer isKindOfClass:[RTCCVPixelBuffer class]]) {
    pb = CVPixelBufferRetain(((RTCCVPixelBuffer*)frame.buffer).pixelBuffer);
  } else {
    pb = antennaNV12([frame.buffer toI420]);
  }
  if (pb == NULL) return;
  CMSampleBufferRef sb = antennaSample(pb);
  CVPixelBufferRelease(pb);
  if (sb == NULL) return;
  const RTCVideoRotation rotation = frame.rotation;
  const BOOL side = rotation == RTCVideoRotation_90 || rotation == RTCVideoRotation_270;
  const CGSize size = side ? CGSizeMake(frame.height, frame.width) : CGSizeMake(frame.width, frame.height);
  dispatch_async(dispatch_get_main_queue(), ^{
    if (rotation != self->_rotation) {
      self->_rotation = rotation;
      [self setNeedsLayout];
    }
    if (!CGSizeEqualToSize(size, self->_frameSize)) {
      self->_frameSize = size;
      if (self.onSize) self.onSize(size);
    }
    if (self->_display.status == AVQueuedSampleBufferRenderingStatusFailed) [self->_display flush];
    [self->_display enqueueSampleBuffer:sb];
    CFRelease(sb);
  });
}

@end

@interface AntennaPip () <AVPictureInPictureControllerDelegate>
@end

@implementation AntennaPip {
  __weak FlutterWebRTCPlugin* _plugin;
  FlutterMethodChannel* _channel;
  AVPictureInPictureController* _pip;
  id _callView;  // AVPictureInPictureVideoCallViewController (iOS 15+)
  AntennaPipView* _view;
  RTCVideoTrack* _track;
  AVCaptureSession* _camera;
}

static AntennaPip* sPip;

+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger>*)messenger plugin:(FlutterWebRTCPlugin*)plugin {
  AntennaPip* p = [[AntennaPip alloc] init];
  p->_plugin = plugin;
  p->_channel = [FlutterMethodChannel methodChannelWithName:@"antenna/pip" binaryMessenger:messenger];
  __weak AntennaPip* weak = p;
  [p->_channel setMethodCallHandler:^(FlutterMethodCall* call, FlutterResult result) {
    [weak handle:call result:result];
  }];
  sPip = p;
}

- (void)handle:(FlutterMethodCall*)call result:(FlutterResult)result {
  NSDictionary* a = [call.arguments isKindOfClass:[NSDictionary class]] ? call.arguments : @{};
  NSLog(@"antenna pip: %@", call.method);
  if ([call.method isEqualToString:@"start"]) {
    NSString* track = [a[@"track"] isKindOfClass:[NSString class]] ? a[@"track"] : @"";
    const BOOL camera = [self keepCamera];
    const BOOL pip = [self startFor:track];
    result(@{@"pip" : @(pip), @"camera" : @(camera)});
  } else if ([call.method isEqualToString:@"stop"]) {
    [self stop];
    result(nil);
  } else {
    result(FlutterMethodNotImplemented);
  }
}

#pragma mark Picture in Picture

- (BOOL)startFor:(NSString*)trackId {
  if (@available(iOS 15.0, *)) {
    if (![AVPictureInPictureController isPictureInPictureSupported]) return NO;
    RTCVideoTrack* track = nil;
    for (RTCPeerConnection* pc in _plugin.peerConnections.allValues) {
      RTCMediaStreamTrack* t = pc.remoteTracks[trackId];
      if ([t isKindOfClass:[RTCVideoTrack class]]) {
        track = (RTCVideoTrack*)t;
        break;
      }
    }
    UIView* source = [self appView];
    if (track == nil || source == nil) return NO;
    [self stopPip];
    AVPictureInPictureVideoCallViewController* vc = [[AVPictureInPictureVideoCallViewController alloc] init];
    // A phone's portrait picture until the first frame tells its real shape
    vc.preferredContentSize = CGSizeMake(1080, 1920);
    AntennaPipView* v = [[AntennaPipView alloc] initWithFrame:vc.view.bounds];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak AVPictureInPictureVideoCallViewController* weakVc = vc;
    v.onSize = ^(CGSize size) {
      if (size.width > 0 && size.height > 0) weakVc.preferredContentSize = size;
    };
    [vc.view addSubview:v];
    [track addRenderer:v];
    AVPictureInPictureControllerContentSource* content =
        [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:source
                                                                       contentViewController:vc];
    AVPictureInPictureController* pip = [[AVPictureInPictureController alloc] initWithContentSource:content];
    pip.canStartPictureInPictureAutomaticallyFromInline = YES;
    pip.delegate = self;
    _pip = pip;
    _callView = vc;
    _view = v;
    _track = track;
    // Back in the app the call screen shows the picture again: the window goes, as FaceTime's does (iOS leaves this to
    // the app). The controller stays, so the next trip to the background opens it again.
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(appBecameActive:)
                                               name:UIApplicationDidBecomeActiveNotification
                                             object:nil];
    return YES;
  }
  return NO;
}

/// The app's Flutter view: the source the window grows from and returns to.
- (UIView*)appView {
  for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    for (UIWindow* w in ((UIWindowScene*)scene).windows) {
      if (w.isKeyWindow && w.rootViewController.view != nil) return w.rootViewController.view;
    }
  }
  return _plugin.viewController.view;
}

- (void)appBecameActive:(NSNotification*)n {
  if (_pip != nil && _pip.isPictureInPictureActive) {
    NSLog(@"antenna pip: back in the app, the window goes");
    [_pip stopPictureInPicture];
  }
}

- (void)stopPip {
  [NSNotificationCenter.defaultCenter removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
  if (_pip != nil) NSLog(@"antenna pip: stop (active %d)", _pip.isPictureInPictureActive);
  if (_pip != nil) {
    [_pip stopPictureInPicture];
    _pip.delegate = nil;
  }
  if (_track != nil && _view != nil) [_track removeRenderer:_view];
  _pip = nil;
  _callView = nil;
  _view = nil;
  _track = nil;
}

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController*)controller {
  NSLog(@"antenna pip: will start");
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController*)controller {
  NSLog(@"antenna pip: started");
}

- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController*)controller {
  NSLog(@"antenna pip: will stop (app %ld)", (long)UIApplication.sharedApplication.applicationState);
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController*)controller {
  NSLog(@"antenna pip: stopped");
}

- (void)pictureInPictureController:(AVPictureInPictureController*)controller
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))completionHandler {
  NSLog(@"antenna pip: restore the app's interface");
  completionHandler(YES);
}

- (void)pictureInPictureController:(AVPictureInPictureController*)controller
    failedToStartPictureInPictureWithError:(NSError*)error {
  NSLog(@"antenna: picture in picture did not start: %@ %ld", error.domain, (long)error.code);
}

#pragma mark The camera in the background

/// Multitasking camera access where iOS offers it; and in any case a word to Dart when the camera stops or comes back.
- (BOOL)keepCamera {
  AVCaptureSession* s = _plugin.videoCapturer.captureSession;
  if (s == nil) return NO;
  [self watch:s];
  if (@available(iOS 16.0, *)) {
    if (s.isMultitaskingCameraAccessSupported) {
      if (!s.isMultitaskingCameraAccessEnabled) {
        [s beginConfiguration];
        s.multitaskingCameraAccessEnabled = YES;
        [s commitConfiguration];
      }
      return s.isMultitaskingCameraAccessEnabled;
    }
  }
  return NO;
}

- (void)watch:(AVCaptureSession*)s {
  if (_camera == s) return;
  [self unwatch];
  _camera = s;
  NSNotificationCenter* c = NSNotificationCenter.defaultCenter;
  [c addObserver:self selector:@selector(interrupted:) name:AVCaptureSessionWasInterruptedNotification object:s];
  [c addObserver:self selector:@selector(resumed:) name:AVCaptureSessionInterruptionEndedNotification object:s];
}

- (void)unwatch {
  if (_camera == nil) return;
  NSNotificationCenter* c = NSNotificationCenter.defaultCenter;
  [c removeObserver:self name:AVCaptureSessionWasInterruptedNotification object:_camera];
  [c removeObserver:self name:AVCaptureSessionInterruptionEndedNotification object:_camera];
  _camera = nil;
}

- (void)interrupted:(NSNotification*)n {
  NSNumber* reason = n.userInfo[AVCaptureSessionInterruptionReasonKey];
  const NSInteger r = reason.integerValue;
  NSLog(@"antenna pip: camera interrupted (reason %ld)", (long)r);
  if (r == AVCaptureSessionInterruptionReasonVideoDeviceNotAvailableInBackground ||
      r == AVCaptureSessionInterruptionReasonVideoDeviceNotAvailableWithMultipleForegroundApps) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self->_channel invokeMethod:@"cameraPaused" arguments:@{@"paused" : @YES}];
    });
  }
}

- (void)resumed:(NSNotification*)n {
  dispatch_async(dispatch_get_main_queue(), ^{
    [self->_channel invokeMethod:@"cameraPaused" arguments:@{@"paused" : @NO}];
  });
}

- (void)stop {
  [self stopPip];
  [self unwatch];
}

@end
#endif
