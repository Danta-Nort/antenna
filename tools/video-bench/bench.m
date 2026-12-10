// SPDX-License-Identifier: AGPL-3.0-only
// The call video bench (docs/research/facetime-video.md): two WebRTC peers in one process on a Mac, the WebRTC SDK
// the app ships (its VideoToolbox encoders, as they are or with TunedEncoder's settings), a raw NV12
// clip fed as the camera at 30 fps, and every packet passing a shaper (rate per schedule, queue, loss, delay).
// It writes one line of numbers a second (stats.csv; summarize.py turns them into a table per link phase), the
// library's log on adaptation (webrtc.log) and the received picture at the given seconds (shot-<t>s.png at the
// decoded size, view-<t>s.png scaled to the 1080p screen).
//
//   bench --clip clip.nv12 --size 1920x1080 --codec h265|h264 --arm sdk|plugin|call|ladder --out dir
//         [--schedule 0:3000,25:800,55:3000] [--seconds 85] [--loss 2] [--delay 20] [--shots 20,40,50,80] [--list]
//
// Arms: sdk = the SDK's encoders as they are; plugin = the app's (AntennaVideoEncoderFactory in the vendored plugin);
// call = wrapped by BenchTunedEncoderFactory with the bench's tuning
// (BENCH_H264 / BENCH_HEVC / BENCH_HEVC_PEAK override it); ladder = call plus a port of the app's former resolution
// ladder (kept to compare).
//
// Built and run by tools/video-bench/run.sh. No window, no camera, no sound.
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <WebRTC/WebRTC.h>
#import <objc/message.h>
#import "AntennaVideoEncoder.h"
#import "TunedEncoder.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static double Now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

#pragma mark - Options

typedef struct {
  double at;
  double kbps;
} Step;

static Step gSteps[16];
static int gStepCount = 0;
static double gLoss = 0.02;
static double gDelay = 0.020;
static double gT0 = 0;  // when the call connected; the schedule and the shots count from here

static int PhaseAt(double t) {
  int phase = 0;
  for (int i = 0; i < gStepCount; i++) {
    if (t >= gSteps[i].at) phase = i;
  }
  return phase;
}

static double RateAt(double now) {
  return gT0 == 0 ? gSteps[0].kbps * 1000 : gSteps[PhaseAt(now - gT0)].kbps * 1000;
}

#pragma mark - The shaped link

// One direction of the link: packets that arrive on `in` leave from `out` towards `dest` after the bottleneck
// (serialised at the schedule's rate, a queue of at most 200 ms of it, random loss) and a fixed delay.
typedef struct {
  double deliver;
  int len;
  uint8_t data[2048];
} Packet;

typedef struct {
  int in;
  int out;
  struct sockaddr_in dest;
  double nextFree;
  Packet* ring;
  int head, count, cap;
  long passed, lostRandom, lostQueue;
} Direction;

static Direction gAB, gBA;
static volatile int gRunning = 1;

static void Admit(Direction* d, const uint8_t* data, int len, double now) {
  if ((double)arc4random() / UINT32_MAX < gLoss) {
    d->lostRandom++;
    return;
  }
  double rate = RateAt(now);
  double backlog = d->nextFree > now ? (d->nextFree - now) * rate / 8 : 0;
  double limit = fmax(rate * 0.2 / 8, 20000);
  if (backlog + len > limit || d->count == d->cap) {
    d->lostQueue++;
    return;
  }
  d->nextFree = fmax(now, d->nextFree) + len * 8.0 / rate;
  Packet* p = &d->ring[(d->head + d->count) % d->cap];
  p->deliver = d->nextFree + gDelay;
  p->len = len;
  memcpy(p->data, data, len);
  d->count++;
}

static void Deliver(Direction* d, double now) {
  while (d->count > 0 && d->ring[d->head].deliver <= now) {
    Packet* p = &d->ring[d->head];
    sendto(d->out, p->data, p->len, 0, (struct sockaddr*)&d->dest, sizeof d->dest);
    d->passed++;
    d->head = (d->head + 1) % d->cap;
    d->count--;
  }
}

static void* ShaperLoop(void* unused) {
  uint8_t buf[2048];
  while (gRunning) {
    struct pollfd fds[2] = {{gAB.in, POLLIN, 0}, {gBA.in, POLLIN, 0}};
    poll(fds, 2, 1);
    double now = Now();
    for (int i = 0; i < 2; i++) {
      if (!(fds[i].revents & POLLIN)) continue;
      Direction* d = i == 0 ? &gAB : &gBA;
      for (;;) {
        ssize_t n = recv(d->in, buf, sizeof buf, MSG_DONTWAIT);
        if (n <= 0) break;
        Admit(d, buf, (int)n, now);
      }
    }
    Deliver(&gAB, now);
    Deliver(&gBA, now);
  }
  return NULL;
}

static int BindUdp(const char* ip, int* port) {
  int fd = socket(AF_INET, SOCK_DGRAM, 0);
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = 0};
  inet_pton(AF_INET, ip, &a.sin_addr);
  if (bind(fd, (struct sockaddr*)&a, sizeof a) != 0) return -1;
  int size = 4 << 20;
  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
  setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
  socklen_t len = sizeof a;
  getsockname(fd, (struct sockaddr*)&a, &len);
  *port = ntohs(a.sin_port);
  return fd;
}

#pragma mark - The camera: a raw NV12 clip at 30 fps, played forward and back

@interface ClipCamera : NSObject
- (instancetype)initWithPath:(NSString*)path width:(int)w height:(int)h source:(RTCVideoSource*)source;
- (void)start;
@end

@implementation ClipCamera {
  const uint8_t* _data;
  size_t _frameBytes;
  int _frames, _w, _h;
  RTCVideoSource* _source;
  RTCVideoCapturer* _capturer;
  CVPixelBufferPoolRef _pool;
}

- (instancetype)initWithPath:(NSString*)path width:(int)w height:(int)h source:(RTCVideoSource*)source {
  self = [super init];
  int fd = open(path.fileSystemRepresentation, O_RDONLY);
  struct stat st;
  fstat(fd, &st);
  _w = w;
  _h = h;
  _frameBytes = (size_t)w * h * 3 / 2;
  // The first 150 frames (5 s, played forward and back), read into memory before the call: a background-priority
  // job reading the file frame by frame from disk cannot keep 30 fps.
  _frames = (int)MIN(st.st_size / _frameBytes, 150);
  uint8_t* data = malloc(_frameBytes * _frames);
  size_t want = _frameBytes * _frames, got = 0;
  while (got < want) {
    ssize_t n = pread(fd, data + got, want - got, got);
    if (n <= 0) break;
    got += n;
  }
  close(fd);
  _data = data;
  _source = source;
  _capturer = [[RTCVideoCapturer alloc] initWithDelegate:source];
  NSDictionary* attrs = @{
    (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    (id)kCVPixelBufferWidthKey : @(w),
    (id)kCVPixelBufferHeightKey : @(h),
    (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &_pool);
  fprintf(stderr, "clip: %d frames of %dx%d\n", _frames, w, h);
  return self;
}

- (void)start {
  [NSThread detachNewThreadWithBlock:^{
    double start = Now();
    for (long k = 0; gRunning; k++) {
      double due = start + k / 30.0;
      double wait = due - Now();
      if (wait > 0) usleep((useconds_t)(wait * 1e6));
      long cycle = 2L * self->_frames - 2;
      long i = k % cycle;
      if (i >= self->_frames) i = cycle - i;
      [self send:(int)i];
    }
  }];
}

- (void)send:(int)index {
  CVPixelBufferRef pb = NULL;
  if (CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &pb) != kCVReturnSuccess) return;
  CVPixelBufferLockBaseAddress(pb, 0);
  const uint8_t* src = _data + (size_t)index * _frameBytes;
  for (int plane = 0; plane < 2; plane++) {
    uint8_t* dst = CVPixelBufferGetBaseAddressOfPlane(pb, plane);
    size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
    int rows = plane == 0 ? _h : _h / 2;
    for (int y = 0; y < rows; y++) memcpy(dst + y * stride, src + (size_t)y * _w, _w);
    src += (size_t)_w * _h;
  }
  CVPixelBufferUnlockBaseAddress(pb, 0);
  RTCCVPixelBuffer* buffer = [[RTCCVPixelBuffer alloc] initWithPixelBuffer:pb];
  int64_t ns = (int64_t)(Now() * 1e9);
  RTCVideoFrame* frame = [[RTCVideoFrame alloc] initWithBuffer:buffer rotation:RTCVideoRotation_0 timeStampNs:ns];
  [_source capturer:_capturer didCaptureVideoFrame:frame];
  CVPixelBufferRelease(pb);
}

@end

#pragma mark - The screen: keeps the last frame, counts freezes, saves pictures

@interface Screen : NSObject <RTCVideoRenderer>
@property(atomic, strong) RTCVideoFrame* last;
@property(atomic) long frames;
@property(atomic) long freezes;
@property(atomic) double frozenSeconds;
@end

@implementation Screen {
  double _lastAt;
  double _avgInterval;
}

- (void)setSize:(CGSize)size {
}

- (void)renderFrame:(nullable RTCVideoFrame*)frame {
  if (frame == nil) return;
  double now = Now();
  // The freeze rule of WebRTC's stats: a gap longer than max(3 × the average interval, the average + 150 ms).
  if (_lastAt > 0) {
    double gap = now - _lastAt;
    if (_avgInterval > 0 && gap > fmax(3 * _avgInterval, _avgInterval + 0.150)) {
      self.freezes++;
      self.frozenSeconds += gap;
    }
    _avgInterval = _avgInterval == 0 ? gap : 0.9 * _avgInterval + 0.1 * gap;
  }
  _lastAt = now;
  self.frames++;
  self.last = frame;
}

@end

/// The blockiness of a picture: the mean luma step across the 8-pixel block edges divided by the mean step elsewhere
/// (both directions). 1.0 is a picture without a grid; a blocky one is well above. `detail`: the mean step elsewhere.
static void Blockiness(id<RTCI420Buffer> b, double* blockiness, double* detail) {
  const uint8_t* y = b.dataY;
  int w = b.width, h = b.height, s = b.strideY;
  double edge = 0, inner = 0;
  long ne = 0, ni = 0;
  for (int r = 0; r < h; r += 2) {
    const uint8_t* row = y + (size_t)r * s;
    for (int x = 1; x < w; x++) {
      int d = abs(row[x] - row[x - 1]);
      if (x % 8 == 0) edge += d, ne++;
      else inner += d, ni++;
    }
  }
  for (int r = 1; r < h; r++) {
    const uint8_t* row = y + (size_t)r * s;
    const uint8_t* up = row - s;
    for (int x = 0; x < w; x += 2) {
      int d = abs(row[x] - up[x]);
      if (r % 8 == 0) edge += d, ne++;
      else inner += d, ni++;
    }
  }
  double e = ne ? edge / ne : 0, i = ni ? inner / ni : 0;
  *blockiness = i > 0 ? e / i : 0;
  *detail = i;
}

static void SavePng(id<RTCI420Buffer> b, NSString* path, int outW, int outH) {
  int w = b.width, h = b.height;
  uint8_t* rgba = malloc((size_t)w * h * 4);
  for (int r = 0; r < h; r++) {
    for (int x = 0; x < w; x++) {
      double Y = 1.164 * (b.dataY[r * b.strideY + x] - 16);
      double U = b.dataU[(r / 2) * b.strideU + x / 2] - 128;
      double V = b.dataV[(r / 2) * b.strideV + x / 2] - 128;
      uint8_t* p = rgba + ((size_t)r * w + x) * 4;
      p[0] = (uint8_t)fmin(255, fmax(0, Y + 1.596 * V));
      p[1] = (uint8_t)fmin(255, fmax(0, Y - 0.392 * U - 0.813 * V));
      p[2] = (uint8_t)fmin(255, fmax(0, Y + 2.017 * U));
      p[3] = 255;
    }
  }
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGContextRef src = CGBitmapContextCreate(rgba, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
  CGImageRef image = CGBitmapContextCreateImage(src);
  if (outW != w || outH != h) {
    // The phone draws a smaller stream with linear filtering; medium interpolation is the closest.
    CGContextRef dst =
        CGBitmapContextCreate(NULL, outW, outH, 8, outW * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGContextSetInterpolationQuality(dst, kCGInterpolationMedium);
    CGContextDrawImage(dst, CGRectMake(0, 0, outW, outH), image);
    CGImageRelease(image);
    image = CGBitmapContextCreateImage(dst);
    CGContextRelease(dst);
  }
  CGImageDestinationRef out = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                              CFSTR("public.png"), 1, NULL);
  CGImageDestinationAddImage(out, image, NULL);
  CGImageDestinationFinalize(out);
  CFRelease(out);
  CGImageRelease(image);
  CGContextRelease(src);
  CGColorSpaceRelease(cs);
  free(rgba);
}

#pragma mark - The QP probe: every encoded frame's QP, for both arms

static pthread_mutex_t gQpLock = PTHREAD_MUTEX_INITIALIZER;
static int gQpMax = 0;      // the largest frame QP since the last stats line
static long gQpFrames = 0;  // frames since the last stats line
static long gQpOver = 0;    // of them, frames above 37 (where H.264 blocks show)
static long gKeyBytes = 0;  // bytes of keyframes since the last stats line

@interface ProbeEncoder : NSObject <RTCVideoEncoder>
@property(nonatomic, strong) id<RTCVideoEncoder> inner;
@end

@implementation ProbeEncoder
- (void)setCallback:(nullable RTCVideoEncoderCallback)callback {
  if (callback == nil) {
    [_inner setCallback:nil];
    return;
  }
  [_inner setCallback:^BOOL(RTCEncodedImage* frame, id<RTCCodecSpecificInfo> info) {
    int qp = frame.qp.intValue;
    pthread_mutex_lock(&gQpLock);
    if (qp > gQpMax) gQpMax = qp;
    gQpFrames++;
    if (qp > 37) gQpOver++;
    if (frame.frameType == RTCFrameTypeVideoFrameKey) gKeyBytes += frame.buffer.length;
    pthread_mutex_unlock(&gQpLock);
    return callback(frame, info);
  }];
}
- (NSInteger)startEncodeWithSettings:(RTCVideoEncoderSettings*)settings numberOfCores:(int)cores {
  return [_inner startEncodeWithSettings:settings numberOfCores:cores];
}
- (NSInteger)releaseEncoder {
  return [_inner releaseEncoder];
}
- (NSInteger)encode:(RTCVideoFrame*)frame
    codecSpecificInfo:(nullable id<RTCCodecSpecificInfo>)info
           frameTypes:(NSArray<NSNumber*>*)frameTypes {
  return [_inner encode:frame codecSpecificInfo:info frameTypes:frameTypes];
}
- (int)setBitrate:(uint32_t)kbit framerate:(uint32_t)fps {
  return [_inner setBitrate:kbit framerate:fps];
}
- (NSString*)implementationName {
  return [_inner implementationName];
}
- (nullable RTCVideoEncoderQpThresholds*)scalingSettings {
  return [_inner scalingSettings];
}
- (NSInteger)resolutionAlignment {
  return _inner.resolutionAlignment;
}
- (BOOL)applyAlignmentToAllSimulcastLayers {
  return _inner.applyAlignmentToAllSimulcastLayers;
}
- (BOOL)supportsNativeHandle {
  return _inner.supportsNativeHandle;
}
@end

@interface ProbeFactory : NSObject <RTCVideoEncoderFactory>
@property(nonatomic, strong) id<RTCVideoEncoderFactory> inner;
@end

@implementation ProbeFactory
- (nullable id<RTCVideoEncoder>)createEncoder:(RTCVideoCodecInfo*)info {
  id<RTCVideoEncoder> encoder = [_inner createEncoder:info];
  if (encoder == nil) return nil;
  ProbeEncoder* probe = [[ProbeEncoder alloc] init];
  probe.inner = encoder;
  return probe;
}
- (NSArray<RTCVideoCodecInfo*>*)supportedCodecs {
  return [_inner supportedCodecs];
}
- (BOOL)respondsToSelector:(SEL)selector {
  return [super respondsToSelector:selector] || [_inner respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
  return [_inner respondsToSelector:selector] ? _inner : nil;
}
@end

#pragma mark - The resolution ladder of webrtc_call.dart (ResolutionLadder in call_video.dart), for the "ladder" arm

static const double kLadderScale[] = {1.0, 1.5, 2.0, 3.0, 4.0};
static const double kLadderMinBps[] = {2500000, 1200000, 600000, 300000, 0};
static int gLadderStep = 1;  // 720p until the first sample, as the app starts
static int gLadderUps = 0;

/// One sample every two seconds: [estimate] in bit/s (< 0: not known), [qp] the average QP since the last sample
/// (NaN: none). A port of ResolutionLadder.sample with minStep 0 (a UDP path); returns whether the step changed.
static BOOL LadderSample(double estimate, double qp, BOOL hevc) {
  const int last = 4;
  double low = hevc ? 26 : 24, high = hevc ? 34 : 33;
  int target = gLadderStep;
  if (estimate >= 0) {
    for (int i = 0; i <= last; i++) {
      if (estimate >= kLadderMinBps[i]) {
        target = i;
        break;
      }
    }
  }
  if (!isnan(qp) && qp > high) target = target > gLadderStep ? target : gLadderStep + 1;
  if (target > last) target = last;
  int before = gLadderStep;
  if (target > gLadderStep) {
    gLadderStep = target;
    gLadderUps = 0;
  } else if (target < gLadderStep && (isnan(qp) || qp < high)) {
    gLadderUps++;
    if (gLadderUps >= 3 && (isnan(qp) || qp <= low + (high - low) / 2)) {
      gLadderStep--;
      gLadderUps = 0;
    }
  } else {
    gLadderUps = 0;
  }
  return gLadderStep != before;
}

#pragma mark - The peers

@interface Peer : NSObject <RTCPeerConnectionDelegate>
@property(nonatomic, copy) NSString* name;
@property(nonatomic, strong) RTCPeerConnection* pc;
@property(nonatomic, strong) NSMutableArray<RTCIceCandidate*>* candidates;
@property(nonatomic, strong) dispatch_semaphore_t gathered;
@property(nonatomic, strong) dispatch_semaphore_t connected;
@property(nonatomic, strong) Screen* screen;
@property(nonatomic, strong) RTCVideoTrack* remoteTrack;
@end

@implementation Peer
- (instancetype)init {
  self = [super init];
  _candidates = [NSMutableArray array];
  _gathered = dispatch_semaphore_create(0);
  _connected = dispatch_semaphore_create(0);
  return self;
}
- (void)peerConnection:(RTCPeerConnection*)pc didChangeSignalingState:(RTCSignalingState)s {
}
- (void)peerConnection:(RTCPeerConnection*)pc didAddStream:(RTCMediaStream*)stream {
}
- (void)peerConnection:(RTCPeerConnection*)pc didRemoveStream:(RTCMediaStream*)stream {
}
- (void)peerConnectionShouldNegotiate:(RTCPeerConnection*)pc {
}
- (void)peerConnection:(RTCPeerConnection*)pc didChangeIceConnectionState:(RTCIceConnectionState)s {
}
- (void)peerConnection:(RTCPeerConnection*)pc didChangeIceGatheringState:(RTCIceGatheringState)s {
  if (s == RTCIceGatheringStateComplete) dispatch_semaphore_signal(_gathered);
}
- (void)peerConnection:(RTCPeerConnection*)pc didGenerateIceCandidate:(RTCIceCandidate*)c {
  @synchronized(_candidates) {
    [_candidates addObject:c];
  }
}
- (void)peerConnection:(RTCPeerConnection*)pc didRemoveIceCandidates:(NSArray<RTCIceCandidate*>*)c {
}
- (void)peerConnection:(RTCPeerConnection*)pc didOpenDataChannel:(RTCDataChannel*)dc {
}
- (void)peerConnection:(RTCPeerConnection*)pc didChangeConnectionState:(RTCPeerConnectionState)s {
  fprintf(stderr, "%s: connection %ld\n", _name.UTF8String, (long)s);
  if (s == RTCPeerConnectionStateConnected) dispatch_semaphore_signal(_connected);
}
- (void)peerConnection:(RTCPeerConnection*)pc
        didAddReceiver:(RTCRtpReceiver*)receiver
               streams:(NSArray<RTCMediaStream*>*)streams {

}
@end

/// x-google-start-bitrate on every video codec of a description, as the app's tuneSdp does (call_video.dart).
static NSString* TuneSdp(NSString* sdp) {
  NSMutableArray<NSString*>* out = [NSMutableArray array];
  NSMutableSet<NSString*>* video = [NSMutableSet set];
  BOOL inVideo = NO;
  NSArray<NSString*>* lines = [sdp componentsSeparatedByString:@"\r\n"];
  for (NSString* l in lines) {
    if ([l hasPrefix:@"m="]) inVideo = [l hasPrefix:@"m=video"];
    if (inVideo && [l hasPrefix:@"a=rtpmap:"]) {
      NSArray* parts = [[l substringFromIndex:9] componentsSeparatedByString:@" "];
      NSString* codec = [[parts[1] componentsSeparatedByString:@"/"][0] uppercaseString];
      if ([@[ @"H264", @"H265", @"VP8", @"VP9", @"AV1" ] containsObject:codec]) [video addObject:parts[0]];
    }
  }
  inVideo = NO;
  for (NSString* l in lines) {
    if ([l hasPrefix:@"m="]) inVideo = [l hasPrefix:@"m=video"];
    if (inVideo && [l hasPrefix:@"a=fmtp:"]) {
      NSString* pt = [[l substringFromIndex:7] componentsSeparatedByString:@" "][0];
      if ([video containsObject:pt] && ![l containsString:@"x-google-start-bitrate"]) {
        [out addObject:[l stringByAppendingString:@";x-google-start-bitrate=1000"]];
        continue;
      }
    }
    [out addObject:l];
  }
  return [out componentsJoinedByString:@"\r\n"];
}

/// [sdp] with [codec]'s payload types first on the m=video line (H.264: only High with packetization mode 1), the
/// order the answer mirrors and the sender follows: the same choice setCodecPreferences makes, applied to the text too
/// so the bench never runs a codec it was not asked for.
static NSString* PreferCodec(NSString* sdp, NSString* codec) {
  NSArray<NSString*>* lines = [sdp componentsSeparatedByString:@"\r\n"];
  NSMutableDictionary<NSString*, NSString*>* names = [NSMutableDictionary dictionary];
  NSMutableDictionary<NSString*, NSString*>* fmtp = [NSMutableDictionary dictionary];
  for (NSString* l in lines) {
    if ([l hasPrefix:@"a=rtpmap:"]) {
      NSArray* p = [[l substringFromIndex:9] componentsSeparatedByString:@" "];
      names[p[0]] = [[p[1] componentsSeparatedByString:@"/"][0] uppercaseString];
    } else if ([l hasPrefix:@"a=fmtp:"]) {
      NSRange sp = [l rangeOfString:@" "];
      fmtp[[l substringWithRange:NSMakeRange(7, sp.location - 7)]] = [l substringFromIndex:sp.location + 1];
    }
  }
  NSMutableArray<NSString*>* out = [NSMutableArray array];
  for (NSString* l in lines) {
    if (![l hasPrefix:@"m=video"]) {
      [out addObject:l];
      continue;
    }
    NSArray<NSString*>* f = [l componentsSeparatedByString:@" "];
    NSMutableArray<NSString*>* first = [NSMutableArray array];
    NSMutableArray<NSString*>* rest = [NSMutableArray array];
    for (NSUInteger i = 3; i < f.count; i++) {
      NSString* pt = f[i];
      NSString* params = fmtp[pt] ?: @"";
      BOOL want = [names[pt] isEqualToString:codec];
      if (want && [codec isEqualToString:@"H264"]) {
        want = [params containsString:@"profile-level-id=64"] && [params containsString:@"packetization-mode=1"];
      }
      [(want ? first : rest) addObject:pt];
    }
    NSArray* head = [f subarrayWithRange:NSMakeRange(0, 3)];
    [out addObject:[[[head arrayByAddingObjectsFromArray:first] arrayByAddingObjectsFromArray:rest]
                       componentsJoinedByString:@" "]];
  }
  return [out componentsJoinedByString:@"\r\n"];
}

static RTCSessionDescription* Await(void (^call)(void (^)(RTCSessionDescription*, NSError*))) {
  __block RTCSessionDescription* result = nil;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  call(^(RTCSessionDescription* sdp, NSError* error) {
    if (error) fprintf(stderr, "sdp: %s\n", error.localizedDescription.UTF8String);
    result = sdp;
    dispatch_semaphore_signal(done);
  });
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  return result;
}

static void AwaitDone(void (^call)(void (^)(NSError*))) {
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  call(^(NSError* error) {
    if (error) fprintf(stderr, "sdp: %s\n", error.localizedDescription.UTF8String);
    dispatch_semaphore_signal(done);
  });
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
}

/// The first UDP IPv4 host candidate (fields: foundation component protocol priority address port typ host …).
static NSArray<NSString*>* HostCandidate(Peer* p) {
  @synchronized(p.candidates) {
    for (RTCIceCandidate* c in p.candidates) {
      NSArray<NSString*>* f = [c.sdp componentsSeparatedByString:@" "];
      if (f.count > 7 && [f[2] isEqualToString:@"udp"] && [f[7] isEqualToString:@"host"] &&
          [f[4] containsString:@"."] && ![f[4] hasPrefix:@"169.254"]) {
        return f;
      }
    }
  }
  return nil;
}

static RTCIceCandidate* Rewritten(NSArray<NSString*>* f, NSString* mid, int port) {
  NSMutableArray* g = [f mutableCopy];
  g[5] = [NSString stringWithFormat:@"%d", port];
  return [[RTCIceCandidate alloc] initWithSdp:[g componentsJoinedByString:@" "] sdpMLineIndex:0 sdpMid:mid];
}

#pragma mark - Stats

static NSDictionary<NSString*, RTCStatistics*>* Stats(RTCPeerConnection* pc) {
  __block NSDictionary* result = nil;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [pc statisticsWithCompletionHandler:^(RTCStatisticsReport* report) {
    result = report.statistics;
    dispatch_semaphore_signal(done);
  }];
  dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
  return result;
}

static RTCStatistics* Find(NSDictionary<NSString*, RTCStatistics*>* stats, NSString* type) {
  for (RTCStatistics* s in stats.allValues) {
    if (![s.type isEqualToString:type]) continue;
    NSObject* kind = s.values[@"kind"];
    if ([type hasSuffix:@"rtp"] && ![@"video" isEqual:kind]) continue;
    return s;
  }
  return nil;
}

static double Num(RTCStatistics* s, NSString* key) {
  NSObject* v = s.values[key];
  return [v isKindOfClass:[NSNumber class]] ? [(NSNumber*)v doubleValue] : 0;
}

#pragma mark - Main

static NSString* Arg(NSArray<NSString*>* args, NSString* name, NSString* fallback) {
  NSUInteger i = [args indexOfObject:name];
  return i != NSNotFound && i + 1 < args.count ? args[i + 1] : fallback;
}

static void ParseTuning(BenchTuning* t) {
  NSDictionary* env = NSProcessInfo.processInfo.environment;
  NSArray* h264 = [env[@"BENCH_H264"] componentsSeparatedByString:@","];
  NSArray* hevc = [env[@"BENCH_HEVC"] componentsSeparatedByString:@","];
  NSArray* peak = [env[@"BENCH_HEVC_PEAK"] componentsSeparatedByString:@","];
  NSArray* peak264 = [env[@"BENCH_H264_PEAK"] componentsSeparatedByString:@","];
  if (peak264.count == 2) t.h264PeakFactor = [peak264[0] doubleValue], t.h264PeakWindow = [peak264[1] doubleValue];
  if (h264.count == 3) {
    t.h264Low = [h264[0] intValue], t.h264High = [h264[1] intValue], t.h264MaxQp = [h264[2] intValue];
  }
  if (hevc.count == 3) {
    t.hevcLow = [hevc[0] intValue], t.hevcHigh = [hevc[1] intValue], t.hevcMaxQp = [hevc[2] intValue];
  }
  if (peak.count == 2) t.hevcPeakFactor = [peak[0] doubleValue], t.hevcPeakWindow = [peak[1] doubleValue];
  fprintf(stderr, "tuning: h264 %d/%d cap %d peak %.2f/%.2fs, hevc %d/%d cap %d peak %.2f/%.2fs\n", t.h264Low,
          t.h264High, t.h264MaxQp, t.h264PeakFactor, t.h264PeakWindow, t.hevcLow, t.hevcHigh, t.hevcMaxQp,
          t.hevcPeakFactor, t.hevcPeakWindow);
}

static int Bench(NSArray<NSString*>* args);

// The SDK hands decoded frames to renderers on the main queue, so the bench runs on a thread of its own and the main
// thread only runs the main queue.
int main(int argc, const char* argv[]) {
  @autoreleasepool {
    NSMutableArray<NSString*>* args = [NSMutableArray array];
    for (int i = 0; i < argc; i++) [args addObject:@(argv[i])];
    [NSThread detachNewThreadWithBlock:^{
      int code = Bench(args);
      fflush(stdout);
      exit(code);
    }];
    dispatch_main();
  }
}

static int Bench(NSArray<NSString*>* args) {
  @autoreleasepool {
    NSString* clip = Arg(args, @"--clip", nil);
    NSArray* size = [Arg(args, @"--size", @"1920x1080") componentsSeparatedByString:@"x"];
    int W = [size[0] intValue], H = [size[1] intValue];
    NSString* codec = [Arg(args, @"--codec", @"h265") uppercaseString];
    NSString* arm = Arg(args, @"--arm", @"sdk");
    NSString* outDir = Arg(args, @"--out", @"out");
    double seconds = [Arg(args, @"--seconds", @"85") doubleValue];
    gLoss = [Arg(args, @"--loss", @"2") doubleValue] / 100;
    gDelay = [Arg(args, @"--delay", @"20") doubleValue] / 1000;
    for (NSString* s in [Arg(args, @"--schedule", @"0:3000,25:800,55:3000") componentsSeparatedByString:@","]) {
      NSArray* p = [s componentsSeparatedByString:@":"];
      gSteps[gStepCount++] = (Step){[p[0] doubleValue], [p[1] doubleValue]};
    }
    NSMutableArray<NSNumber*>* shots = [NSMutableArray array];
    for (NSString* s in [Arg(args, @"--shots", @"20,40,50,80") componentsSeparatedByString:@","]) {
      [shots addObject:@([s doubleValue])];
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:outDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    if (clip == nil) {
      fprintf(stderr, "usage: bench --clip file.nv12 [options]\n");
      return 2;
    }

    // The library's own log, filtered to what explains the picture: adaptation, drops, the encoder's sessions.
    NSString* logPath = [outDir stringByAppendingPathComponent:@"webrtc.log"];
    [[NSFileManager defaultManager] createFileAtPath:logPath contents:nil attributes:nil];
    NSFileHandle* log = [NSFileHandle fileHandleForWritingAtPath:logPath];
    __block long encoderDrops = 0;
    RTCCallbackLogger* logger = [[RTCCallbackLogger alloc] init];
    logger.severity = RTCLoggingSeverityInfo;
    [logger start:^(NSString* message) {
      if ([message containsString:@"dropped frame"]) {
        encoderDrops++;
        return;
      }
      if ([message containsString:@"scalability_modes"]) return;
      NSArray* keys = @[ @"dapt", @"QualityScaler", @"rade", @"LowLatency", @"hw accl", @"maxQP", @"keyframe",
                       @"robe", @"veruse", @"bandwidth drop", @"Antenna" ];
      for (NSString* k in keys) {
        if ([message containsString:k]) {
          [log writeData:[[NSString stringWithFormat:@"%.2f %@", gT0 ? Now() - gT0 : 0, message]
                             dataUsingEncoding:NSUTF8StringEncoding]];
          break;
        }
      }
    }];

    RTCInitializeSSL();
    // libwebrtc's field trials from BENCH_TRIALS (";" for "," inside a value). Note: on macOS the
    // WebRTC-Video-QualityScaling experiment is on unless disabled (its own H.264 thresholds and QP smoothing); on iOS
    // it is off unless enabled. "WebRTC-Video-QualityScaling/Disabled/" makes the bench behave as an iPhone does.
    NSString* trials = NSProcessInfo.processInfo.environment[@"BENCH_TRIALS"];
    trials = [trials stringByReplacingOccurrencesOfString:@";" withString:@","];
    if (trials.length > 0) {
      [RTCPeerConnectionFactory configureFieldTrials:trials];
      fprintf(stderr, "field trials: %s\n", trials.UTF8String);
    }
    // BENCH_MAXQP: a ceiling on each H.264 frame's QP set inside the SDK's encoder (our own WebRTC build's
    // +[RTCVideoEncoderH264 setMaxAllowedFrameQp:]; the published SDK has no such method and ignores it).
    int maxQp = [NSProcessInfo.processInfo.environment[@"BENCH_MAXQP"] intValue];
    if (maxQp > 0) {
      SEL set = NSSelectorFromString(@"setMaxAllowedFrameQp:");
      if ([RTCVideoEncoderH264 respondsToSelector:set]) {
        ((void (*)(id, SEL, int))objc_msgSend)([RTCVideoEncoderH264 class], set, maxQp);
        fprintf(stderr, "max frame QP: %d\n", maxQp);
      } else {
        fprintf(stderr, "max frame QP: not in this WebRTC build\n");
      }
    }
    id<RTCVideoEncoderFactory> encoders = [[RTCDefaultVideoEncoderFactory alloc] init];
    BOOL ladder = [arm isEqualToString:@"ladder"];
    if ([arm isEqualToString:@"plugin"]) {  // the app's own encoder factory (the vendored plugin), as calls use it
      encoders = [[AntennaVideoEncoderFactory alloc] initWithFactory:encoders];
      fprintf(stderr, "plugin: H.264 thresholds %d/%d\n", [AntennaVideoEncoderFactory h264Low],
              [AntennaVideoEncoderFactory h264High]);
    }
    if ([arm isEqualToString:@"call"] || ladder) {
      BenchTuning* tuning = [BenchTuning callDefaults];
      ParseTuning(tuning);
      encoders = [[BenchTunedEncoderFactory alloc] initWithFactory:encoders tuning:tuning];
    }
    // The probe only watches the frames; the encoders and their settings are the arm's.
    ProbeFactory* probe = [[ProbeFactory alloc] init];
    probe.inner = encoders;
    encoders = probe;
    // As the plugin builds it (FlutterWebRTCPlugin.m): the simulcast factory over the same primary and fallback.
    id<RTCVideoEncoderFactory> simulcast = [[RTCVideoEncoderFactorySimulcast alloc] initWithPrimary:encoders
                                                                                           fallback:encoders];
    RTCPeerConnectionFactory* factory =
        [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:simulcast
                                                  decoderFactory:[[RTCDefaultVideoDecoderFactory alloc] init]];

    RTCConfiguration* config = [[RTCConfiguration alloc] init];
    config.sdpSemantics = RTCSdpSemanticsUnifiedPlan;
    config.bundlePolicy = RTCBundlePolicyMaxBundle;
    config.rtcpMuxPolicy = RTCRtcpMuxPolicyRequire;
    config.tcpCandidatePolicy = RTCTcpCandidatePolicyDisabled;
    RTCMediaConstraints* none = [[RTCMediaConstraints alloc] initWithMandatoryConstraints:@{} optionalConstraints:@{}];

    Peer* a = [[Peer alloc] init];
    a.name = @"sender";
    Peer* b = [[Peer alloc] init];
    b.name = @"receiver";
    b.screen = [[Screen alloc] init];
    a.pc = [factory peerConnectionWithConfiguration:config constraints:none delegate:a];
    b.pc = [factory peerConnectionWithConfiguration:config constraints:none delegate:b];

    RTCVideoSource* source = [factory videoSource];
    RTCVideoTrack* track = [factory videoTrackWithSource:source trackId:@"camera"];
    RTCRtpTransceiverInit* init = [[RTCRtpTransceiverInit alloc] init];
    init.direction = RTCRtpTransceiverDirectionSendOnly;
    init.streamIds = @[ @"call" ];
    RTCRtpTransceiver* t = [a.pc addTransceiverWithTrack:track init:init];

    // The codec order of call_video.dart: the chosen codec first (H.264: High, packetization mode 1).
    NSMutableArray<RTCRtpCodecCapability*>* order = [NSMutableArray array];
    NSArray<RTCRtpCodecCapability*>* caps = [factory rtpSenderCapabilitiesForKind:kRTCMediaStreamTrackKindVideo].codecs;
    for (RTCRtpCodecCapability* c in caps) {
      BOOL high = [c.parameters[@"profile-level-id"] hasPrefix:@"64"] &&
                  [c.parameters[@"packetization-mode"] isEqualToString:@"1"];
      if ([c.name isEqualToString:codec] && ([codec isEqualToString:@"H265"] || high)) [order addObject:c];
    }

    for (RTCRtpCodecCapability* c in caps) {
      if (![order containsObject:c] && ![c.name isEqualToString:@"H265"] && ![c.name isEqualToString:@"H264"]) {
        [order addObject:c];
      }
    }
    if ([args containsObject:@"--list"]) {  // the codecs this SDK sends and receives
      for (RTCRtpCodecCapability* c in caps) {
        printf("send %s %s\n", c.mimeType.UTF8String, c.parameters.description.UTF8String);
      }
      for (RTCRtpCodecCapability* c in [factory rtpReceiverCapabilitiesForKind:kRTCMediaStreamTrackKindVideo].codecs) {
        printf("recv %s\n", c.mimeType.UTF8String);
      }
      return 0;
    }
    NSError* error = nil;
    if (order.count > 0 && ![t setCodecPreferences:order error:&error]) {
      fprintf(stderr, "codec order: %s\n", error.description.UTF8String);
    }

    // The sender as webrtc_call.dart tunes it: up to 3.5 Mbit/s, 30 fps, full size, `balanced`.
    void (^tune)(void) = ^{
      RTCRtpParameters* p = t.sender.parameters;
      p.degradationPreference = @(RTCDegradationPreferenceBalanced);
      for (RTCRtpEncodingParameters* e in p.encodings) {
        e.maxBitrateBps = @3500000;
        e.maxFramerate = @30;
        e.scaleResolutionDownBy = @(ladder ? kLadderScale[gLadderStep] : 1.0);
      }
      t.sender.parameters = p;
    };
    tune();

    RTCSessionDescription* offer = Await(^(void (^k)(RTCSessionDescription*, NSError*)) {
      [a.pc offerForConstraints:none completionHandler:k];
    });
    offer = [[RTCSessionDescription alloc] initWithType:RTCSdpTypeOffer sdp:PreferCodec(offer.sdp, codec)];
    AwaitDone(^(void (^k)(NSError*)) {
      [a.pc setLocalDescription:offer completionHandler:k];
    });
    AwaitDone(^(void (^k)(NSError*)) {
      [b.pc setRemoteDescription:[[RTCSessionDescription alloc] initWithType:RTCSdpTypeOffer sdp:TuneSdp(offer.sdp)]
               completionHandler:k];
    });
    RTCSessionDescription* answer = Await(^(void (^k)(RTCSessionDescription*, NSError*)) {
      [b.pc answerForConstraints:none completionHandler:k];
    });
    AwaitDone(^(void (^k)(NSError*)) {
      [b.pc setLocalDescription:answer completionHandler:k];
    });
    AwaitDone(^(void (^k)(NSError*)) {
      [a.pc setRemoteDescription:[[RTCSessionDescription alloc] initWithType:RTCSdpTypeAnswer
                                                                        sdp:PreferCodec(TuneSdp(answer.sdp), codec)]
               completionHandler:k];
    });
    for (RTCRtpTransceiver* r in b.pc.transceivers) {
      RTCMediaStreamTrack* track = r.receiver.track;
      if (![track.kind isEqualToString:@"video"]) continue;
      // The wrapper owns the renderer's adapter and removes it when freed, so it lives as long as the call.
      b.remoteTrack = (RTCVideoTrack*)track;
      [b.remoteTrack addRenderer:b.screen];
    }
    dispatch_semaphore_wait(a.gathered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    dispatch_semaphore_wait(b.gathered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));

    // Each side learns only the other's address through the shaper, so every packet takes the shaped path.
    NSArray<NSString*>* ca = HostCandidate(a);
    NSArray<NSString*>* cb = HostCandidate(b);
    if (ca == nil || cb == nil) {
      fprintf(stderr, "no UDP IPv4 host candidate\n");
      return 4;
    }
    int portA = 0, portB = 0;
    const char* ip = [ca[4] UTF8String];
    int fdA = BindUdp(ip, &portA);  // stands for the sender towards the receiver
    int fdB = BindUdp(ip, &portB);  // stands for the receiver towards the sender
    gAB = (Direction){.in = fdB, .out = fdA, .cap = 8192};
    gBA = (Direction){.in = fdA, .out = fdB, .cap = 8192};
    gAB.ring = calloc(gAB.cap, sizeof(Packet));
    gBA.ring = calloc(gBA.cap, sizeof(Packet));
    gAB.dest = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons([cb[5] intValue])};
    inet_pton(AF_INET, [cb[4] UTF8String], &gAB.dest.sin_addr);
    gBA.dest = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons([ca[5] intValue])};
    inet_pton(AF_INET, [ca[4] UTF8String], &gBA.dest.sin_addr);
    pthread_t shaper;
    pthread_create(&shaper, NULL, ShaperLoop, NULL);
    NSString* mid = t.mid;
    [b.pc addIceCandidate:Rewritten(ca, mid, portA)
        completionHandler:^(NSError* e) {
        }];
    [a.pc addIceCandidate:Rewritten(cb, mid, portB)
        completionHandler:^(NSError* e) {
        }];

    ClipCamera* camera = [[ClipCamera alloc] initWithPath:clip width:W height:H source:source];
    [camera start];
    if (dispatch_semaphore_wait(a.connected, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0) {
      fprintf(stderr, "no connection\n");
      return 5;
    }
    gT0 = Now();
    tune();
    fprintf(stderr, "connected: %s, %s arm, link %s, loss %.1f%%, delay %.0f ms\n", codec.UTF8String, arm.UTF8String,
            [Arg(args, @"--schedule", @"0:3000,25:800,55:3000") UTF8String], gLoss * 100, gDelay * 1000);

    NSString* csvPath = [outDir stringByAppendingPathComponent:@"stats.csv"];
    NSMutableString* csv = [NSMutableString stringWithString:
        @"t,phase,link_kbps,est_kbps,target_kbps,sent_kbps,enc_w,enc_h,enc_fps,enc_qp,limit,recv_w,recv_h,recv_fps,"
        @"freezes,frozen_s,lost_pct,nack,pli,keyframes,encoder_drops,blockiness,detail,codec,qp_max,frames_qp_over_37,"
        @"frames,key_kb\n"];
    double lastBytes = 0, lastQp = 0, lastEncoded = 0, lastDecoded = 0, lastLost = 0, lastRecv = 0;
    double ladderQp = -1, ladderFrames = -1;
    NSUInteger nextShot = 0;
    for (int tick = 1; tick <= (int)seconds; tick++) {
      double due = gT0 + tick;
      while (Now() < due) usleep(5000);
      double now = Now() - gT0;
      NSDictionary* sa = Stats(a.pc);
      NSDictionary* sb = Stats(b.pc);
      RTCStatistics* out = Find(sa, @"outbound-rtp");
      RTCStatistics* in = Find(sb, @"inbound-rtp");
      RTCStatistics* pair = nil;
      for (RTCStatistics* s in sa.allValues) {
        if ([s.type isEqualToString:@"candidate-pair"] && [@YES isEqual:s.values[@"nominated"]] &&
            [@"succeeded" isEqual:s.values[@"state"]]) {
          pair = s;
        }
      }
      NSString* codecName = @"";
      RTCStatistics* codecStat = sa[out.values[@"codecId"]];
      if ([codecStat.values[@"mimeType"] isKindOfClass:[NSString class]]) {
        codecName = (NSString*)codecStat.values[@"mimeType"];
      }
      if (tick == 2) {
        fprintf(stderr, "codec in use: %s %s, encoder %s\n", codecName.UTF8String,
                [codecStat.values[@"sdpFmtpLine"] description].UTF8String,
                [out.values[@"encoderImplementation"] description].UTF8String);
      }
      double bytes = Num(out, @"bytesSent"), qp = Num(out, @"qpSum"), enc = Num(out, @"framesEncoded");
      double dec = Num(in, @"framesDecoded"), lost = Num(in, @"packetsLost"), recv = Num(in, @"packetsReceived");
      double qpAvg = enc > lastEncoded ? (qp - lastQp) / (enc - lastEncoded) : NAN;
      double expected = recv - lastRecv + lost - lastLost;
      double lostPct = expected > 0 ? 100 * (lost - lastLost) / expected : 0;
      double blockiness = 0, detail = 0;
      RTCVideoFrame* frame = b.screen.last;
      id<RTCI420Buffer> i420 = frame ? [frame.buffer toI420] : nil;
      if (i420) Blockiness(i420, &blockiness, &detail);
      NSString* limit = [out.values[@"qualityLimitationReason"] isKindOfClass:[NSString class]]
                            ? (NSString*)out.values[@"qualityLimitationReason"]
                            : @"";
      [csv appendFormat:@"%.0f,%d,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.1f,%.2f,%@,%.0f,%.0f,%.1f,%.0f,%.2f,%.2f,%.0f,%.0f,"
                        @"%.0f,%ld,%.3f,%.2f,%@\n",
                        now, PhaseAt(now), RateAt(Now()) / 1000, Num(pair, @"availableOutgoingBitrate") / 1000,
                        Num(out, @"targetBitrate") / 1000, (bytes - lastBytes) * 8 / 1000, Num(out, @"frameWidth"),
                        Num(out, @"frameHeight"), Num(out, @"framesPerSecond"), qpAvg, limit,
                        Num(in, @"frameWidth"), Num(in, @"frameHeight"), dec - lastDecoded,
                        (double)b.screen.freezes, b.screen.frozenSeconds, lostPct, Num(out, @"nackCount"),
                        Num(out, @"pliCount"), Num(out, @"keyFramesEncoded"), encoderDrops, blockiness, detail,
                        codecName];
      if (ladder && tick % 2 == 0) {
        BOOL fresh = ladderFrames >= 0 && enc > ladderFrames && qp >= ladderQp;
        double avg = fresh ? (qp - ladderQp) / (enc - ladderFrames) : NAN;
        ladderQp = qp, ladderFrames = enc;
        double est = pair ? Num(pair, @"availableOutgoingBitrate") : -1;
        if (LadderSample(est > 0 ? est : -1, avg, [codec isEqualToString:@"H265"])) {
          tune();
          fprintf(stderr, "%.0f ladder: step %d (scale %.1f), estimate %.0f, qp %.1f\n", now, gLadderStep,
                  kLadderScale[gLadderStep], est, avg);
        }
      }
      pthread_mutex_lock(&gQpLock);
      [csv deleteCharactersInRange:NSMakeRange(csv.length - 1, 1)];
      [csv appendFormat:@",%d,%ld,%ld,%.0f\n", gQpMax, gQpOver, gQpFrames, gKeyBytes / 1000.0];
      gQpMax = 0, gQpOver = 0, gQpFrames = 0, gKeyBytes = 0;
      pthread_mutex_unlock(&gQpLock);
      lastBytes = bytes, lastQp = qp, lastEncoded = enc, lastDecoded = dec, lastLost = lost, lastRecv = recv;
      if (nextShot < shots.count && now >= shots[nextShot].doubleValue && i420) {
        int t = (int)round(shots[nextShot].doubleValue);
        SavePng(i420, [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"shot-%02ds.png", t]],
                i420.width, i420.height);
        SavePng(i420, [outDir stringByAppendingPathComponent:[NSString stringWithFormat:@"view-%02ds.png", t]], W, H);
        nextShot++;
      }
      [csv writeToFile:csvPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    fprintf(stderr, "screen: %ld frames, %ld freezes\n", b.screen.frames, b.screen.freezes);
    fprintf(stderr, "shaper: a→b passed %ld, random loss %ld, queue loss %ld; b→a passed %ld\n", gAB.passed,
            gAB.lostRandom, gAB.lostQueue, gBA.passed);
    gRunning = 0;
    [logger stop];
    [a.pc close];
    [b.pc close];
    return 0;
  }
}
