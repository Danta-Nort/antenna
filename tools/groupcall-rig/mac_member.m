// SPDX-License-Identifier: AGPL-3.0-only
// A group call member with the real frame cryptor (D-210): libwebrtc's FrameCryptor of the WebRTC SDK the app ships,
// keyed with the group's SFrame keys that the Antenna core in this same process derives (libantenna_mobile, D-203),
// exactly the path of the phone. No window, camera, microphone or sound: the video is a drawn moving pattern fed as a
// camera and encoded to H.264 by VideoToolbox, nothing is played. The SFU's signalling goes through `sfu-check bridge` (a child process that never sees a
// key or a frame).
//
//   mac_member --data-dir D --links-dir L --password-file F --group NAME \
//              --bridge sfu-check --sfu ws://127.0.0.1:PORT --seconds 50 --out mac.json [--relay n0] [--wait 600]
//              [--negative-control-no-cryptor yes]
//
// It joins the group's running call, publishes H.264 through a sender cryptor made and enabled before the offer, gives
// every received track a receiver cryptor, follows the group's epoch (new keys from the core for every participant,
// its own sender switched to the new key index at once) and reports, per sender: frames decoded (only frames that
// decrypted can be decoded), and every cryptor state change with its time. Built and run by tools/groupcall-rig.

#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

#include <stdint.h>
#include <time.h>
#include <unistd.h>

#pragma mark - The core's C ABI (crates/antenna-mobile/src/ffi.rs)

typedef void (*antenna_on_data)(int64_t, uint8_t *, int64_t);
extern int32_t antenna_mobile_start(const char *, const char *, const char *, const char *, antenna_on_data);
extern int64_t antenna_mobile_open(void);
extern int32_t antenna_mobile_write(int64_t, const uint8_t *, int64_t);
extern void antenna_mobile_free(uint8_t *, int64_t);
extern int32_t antenna_mobile_stop(void);
extern int64_t antenna_mobile_group_call_key(const char *, uint64_t, uint32_t, uint64_t, uint8_t *, int64_t);
extern int64_t antenna_mobile_last_error(uint8_t *, int64_t);

static double Now(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

static double gT0;
static long Ms(void) { return (long)((Now() - gT0) * 1000); }

#pragma mark - Control lines over in-process connections

@interface Conn : NSObject
@property(nonatomic) int64_t cid;
@property(nonatomic, strong) NSMutableData *buf;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *lines;
@property(nonatomic, strong) NSCondition *cond;
@property(nonatomic) BOOL ended;
@end
@implementation Conn
@end

static NSMutableDictionary<NSNumber *, Conn *> *gConns;
static NSLock *gConnsLock;

static void OnData(int64_t cid, uint8_t *bytes, int64_t len) {
  NSData *data = len > 0 && bytes ? [NSData dataWithBytes:bytes length:(NSUInteger)len] : nil;
  if (bytes && len > 0) antenna_mobile_free(bytes, len);
  [gConnsLock lock];
  Conn *c = gConns[@(cid)];
  [gConnsLock unlock];
  if (!c) return;
  [c.cond lock];
  if (!data) {
    c.ended = YES;
  } else {
    [c.buf appendData:data];
    while (YES) {
      const char *p = c.buf.bytes;
      const char *nl = memchr(p, '\n', c.buf.length);
      if (!nl) break;
      NSUInteger n = (NSUInteger)(nl - p);
      NSDictionary *m = [NSJSONSerialization JSONObjectWithData:[c.buf subdataWithRange:NSMakeRange(0, n)] options:0 error:nil];
      [c.buf replaceBytesInRange:NSMakeRange(0, n + 1) withBytes:NULL length:0];
      if ([m isKindOfClass:[NSDictionary class]]) [c.lines addObject:m];
    }
  }
  [c.cond broadcast];
  [c.cond unlock];
}

static Conn *Open(void) {
  Conn *c = [Conn new];
  c.buf = [NSMutableData data];
  c.lines = [NSMutableArray array];
  c.cond = [NSCondition new];
  [gConnsLock lock];
  c.cid = antenna_mobile_open();
  if (c.cid > 0) gConns[@(c.cid)] = c;
  [gConnsLock unlock];
  return c.cid > 0 ? c : nil;
}

static void Send(Conn *c, NSDictionary *v) {
  NSMutableData *d = [[NSJSONSerialization dataWithJSONObject:v options:0 error:nil] mutableCopy];
  [d appendBytes:"\n" length:1];
  antenna_mobile_write(c.cid, d.bytes, (int64_t)d.length);
}

static NSDictionary *Next(Conn *c, double timeout) {
  NSDate *until = [NSDate dateWithTimeIntervalSinceNow:timeout];
  [c.cond lock];
  while (c.lines.count == 0 && !c.ended) {
    if (![c.cond waitUntilDate:until]) break;
  }
  NSDictionary *m = nil;
  if (c.lines.count) {
    m = c.lines[0];
    [c.lines removeObjectAtIndex:0];
  }
  [c.cond unlock];
  return m;
}

static Conn *Hello(NSString *session) {
  Conn *c = Open();
  if (!c) return nil;
  NSMutableDictionary *h = [@{@"proto" : @"x-control/9", @"role" : @"owner"} mutableCopy];
  if (session) h[@"session"] = session;
  Send(c, @{@"hello" : h});
  NSDictionary *m = Next(c, 10);
  return m[@"hello_ok"] ? c : nil;
}

static NSString *gSession;

/// One request on a connection of its own (a control connection carries one request and its answer).
static NSDictionary *Request(NSDictionary *req) {
  Conn *c = Hello(gSession);
  if (!c) return nil;
  Send(c, @{@"req" : req});
  NSDictionary *out = nil;
  for (;;) {
    NSDictionary *m = Next(c, 60);
    if (!m) break;
    if (m[@"ok"]) {
      out = m[@"ok"];
      break;
    }
    if (m[@"err"]) {
      fprintf(stderr, "request %s: %s\n", [req[@"cmd"] UTF8String], [[m[@"err"] description] UTF8String]);
      break;
    }
  }
  return out;
}

#pragma mark - The member

@interface Member : NSObject <RTCPeerConnectionDelegate, RTCFrameCryptorDelegate>
@end

@implementation Member {
  dispatch_queue_t _q;
  NSString *_group, *_groupId, *_call, *_identity, *_sfu, *_bridgePath;
  uint64_t _epoch;
  NSMutableDictionary<NSString *, NSDictionary *> *_parts;  // sid → {index, ctx, member, you}
  NSMutableDictionary<NSString *, NSString *> *_sfuIds;     // PA_… → identity
  RTCPeerConnectionFactory *_factory;
  RTCPeerConnection *_pub, *_sub;
  RTCFrameCryptorKeyProvider *_keys;
  RTCFrameCryptor *_sendCryptor;
  NSMutableArray<RTCFrameCryptor *> *_recvCryptors;
  NSMutableDictionary<NSString *, RTCRtpReceiver *> *_receivers;  // identity → its video receiver
  NSHashTable<RTCRtpReceiver *> *_protected;                       // every receiver given a cryptor
  NSTask *_bridge;
  NSFileHandle *_toBridge;
  BOOL _pubDescribed, _subDescribed, _pubRemote, _subRemote;
  NSMutableArray *_pubOwn, *_subOwn, *_pubEarly, *_subEarly;
  dispatch_semaphore_t _published, _answered;
  NSString *_trackId;
  RTCVideoSource *_source;
  RTCVideoCapturer *_capturer;
  CVPixelBufferPoolRef _pool;
  volatile BOOL _running;
  NSMutableDictionary *_report;
  NSMutableArray *_states;
  long _epochAtMs;
}

- (instancetype)init {
  self = [super init];
  _q = dispatch_queue_create("member", DISPATCH_QUEUE_SERIAL);
  _parts = [NSMutableDictionary dictionary];
  _sfuIds = [NSMutableDictionary dictionary];
  _recvCryptors = [NSMutableArray array];
  _receivers = [NSMutableDictionary dictionary];
  _protected = [NSHashTable weakObjectsHashTable];
  _pubOwn = [NSMutableArray array];
  _subOwn = [NSMutableArray array];
  _pubEarly = [NSMutableArray array];
  _subEarly = [NSMutableArray array];
  _published = dispatch_semaphore_create(0);
  _answered = dispatch_semaphore_create(0);
  _states = [NSMutableArray array];
  _report = [@{@"name" : @"mac", @"cryptor" : @"libwebrtc FrameCryptor (WebRTC SDK)", @"epochs" : [NSMutableArray array],
               @"epoch_at_ms" : [NSMutableArray array], @"cryptor_states" : _states,
               @"senders" : [NSMutableDictionary dictionary], @"errors" : [NSMutableArray array]} mutableCopy];
  return self;
}

- (void)fail:(NSString *)why {
  fprintf(stderr, "mac_member: %s\n", why.UTF8String);
  @synchronized(_report) {
    [_report[@"errors"] addObject:why];
  }
}

#pragma mark Keys

- (void)takeCall:(NSDictionary *)call {
  for (NSDictionary *p in call[@"participants"]) {
    if (![p[@"index"] isKindOfClass:[NSNumber class]]) continue;
    _parts[p[@"sid"]] = p;
  }
}

/// Every participant's key of the current epoch from the core, into the cryptor's key provider at `epoch % 16`; this
/// device's sender switches to that index at once.
- (BOOL)rekey {
  int idx = (int)(_epoch % 16);
  BOOL own = NO;
  for (NSString *sid in _parts) {
    NSDictionary *p = _parts[sid];
    uint8_t key[64];
    int64_t n = antenna_mobile_group_call_key(_groupId.UTF8String, _epoch, [p[@"index"] unsignedIntValue],
                                              [p[@"ctx"] unsignedLongLongValue], key, sizeof key);
    if (n <= 0) {
      [self fail:[NSString stringWithFormat:@"no key for %@ in epoch %llu", sid, _epoch]];
      continue;
    }
    [_keys setKey:[NSData dataWithBytes:key length:(NSUInteger)n] withIndex:idx forParticipant:sid];
    memset(key, 0, sizeof key);
    if ([p[@"you"] boolValue]) own = YES;
  }
  if (_sendCryptor) _sendCryptor.keyIndex = idx;
  return own;
}

#pragma mark Bridge

- (void)toBridge:(NSDictionary *)v {
  NSMutableData *d = [[NSJSONSerialization dataWithJSONObject:v options:0 error:nil] mutableCopy];
  [d appendBytes:"\n" length:1];
  @synchronized(self) {
    [_toBridge writeData:d];
  }
}

- (void)startBridge:(NSString *)token {
  NSString *tf = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
  [[NSFileManager defaultManager] createFileAtPath:tf contents:[token dataUsingEncoding:NSUTF8StringEncoding]
                                        attributes:@{NSFilePosixPermissions : @0600}];
  _bridge = [NSTask new];
  _bridge.executableURL = [NSURL fileURLWithPath:_bridgePath];
  _bridge.arguments = @[ @"bridge", @"--url", _sfu, @"--token-file", tf ];
  NSPipe *in = [NSPipe pipe], *out = [NSPipe pipe];
  _bridge.standardInput = in;
  _bridge.standardOutput = out;
  _toBridge = in.fileHandleForWriting;
  NSError *err = nil;
  if (![_bridge launchAndReturnError:&err]) {
    [self fail:@"the bridge did not start"];
    return;
  }
  NSFileHandle *rd = out.fileHandleForReading;
  [NSThread detachNewThreadWithBlock:^{
    NSMutableData *buf = [NSMutableData data];
    for (;;) {
      NSData *d = [rd availableData];
      if (d.length == 0) break;
      [buf appendData:d];
      for (;;) {
        const char *p = buf.bytes;
        const char *nl = memchr(p, '\n', buf.length);
        if (!nl) break;
        NSUInteger n = (NSUInteger)(nl - p);
        NSDictionary *m = [NSJSONSerialization JSONObjectWithData:[buf subdataWithRange:NSMakeRange(0, n)] options:0 error:nil];
        [buf replaceBytesInRange:NSMakeRange(0, n + 1) withBytes:NULL length:0];
        if ([m isKindOfClass:[NSDictionary class]]) dispatch_async(self->_q, ^{ [self fromBridge:m]; });
      }
    }
    [[NSFileManager defaultManager] removeItemAtPath:tf error:nil];
  }];
}

- (void)fromBridge:(NSDictionary *)m {
  NSString *t = m[@"t"];
  if ([t isEqual:@"join"]) {
    for (NSDictionary *o in m[@"others"]) _sfuIds[o[@"sid"]] = o[@"identity"];
  } else if ([t isEqual:@"update"]) {
    for (NSDictionary *o in m[@"participants"]) {
      if ([o[@"gone"] boolValue]) [_sfuIds removeObjectForKey:o[@"sid"]];
      else _sfuIds[o[@"sid"]] = o[@"identity"];
    }
  } else if ([t isEqual:@"published"]) {
    dispatch_semaphore_signal(_published);
  } else if ([t isEqual:@"answer"]) {
    RTCSessionDescription *d = [[RTCSessionDescription alloc] initWithType:RTCSdpTypeAnswer sdp:m[@"sdp"]];
    [_pub setRemoteDescription:d completionHandler:^(NSError *e) {
      dispatch_async(self->_q, ^{
        self->_pubRemote = YES;
        for (RTCIceCandidate *c in self->_pubEarly) [self->_pub addIceCandidate:c completionHandler:^(NSError *e2) {}];
        [self->_pubEarly removeAllObjects];
        dispatch_semaphore_signal(self->_answered);
      });
    }];
  } else if ([t isEqual:@"offer"]) {
    [self answerSubscriber:m[@"sdp"] id:m[@"id"]];
  } else if ([t isEqual:@"trickle"]) {
    NSDictionary *c = [NSJSONSerialization JSONObjectWithData:[m[@"candidate"] dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0 error:nil];
    if (![c isKindOfClass:[NSDictionary class]]) return;
    id mid = c[@"sdpMid"], line = c[@"sdpMLineIndex"];
    RTCIceCandidate *cand = [[RTCIceCandidate alloc] initWithSdp:c[@"candidate"]
                                                   sdpMLineIndex:[line isKindOfClass:[NSNumber class]] ? [line intValue] : 0
                                                          sdpMid:[mid isKindOfClass:[NSString class]] ? mid : nil];
    BOOL sub = [m[@"target"] intValue] == 1;
    if (sub ? _subRemote : _pubRemote) {
      [(sub ? _sub : _pub) addIceCandidate:cand completionHandler:^(NSError *e) {}];
    } else {
      [(sub ? _subEarly : _pubEarly) addObject:cand];
    }
  } else if ([t isEqual:@"closed"]) {
    [self fail:@"the SFU closed the session"];
  }
}

- (void)answerSubscriber:(NSString *)sdp id:(NSNumber *)sid {
  RTCSessionDescription *d = [[RTCSessionDescription alloc] initWithType:RTCSdpTypeOffer sdp:sdp];
  [_sub setRemoteDescription:d completionHandler:^(NSError *e) {
    dispatch_async(self->_q, ^{
      self->_subRemote = YES;
      for (RTCIceCandidate *c in self->_subEarly) [self->_sub addIceCandidate:c completionHandler:^(NSError *e2) {}];
      [self->_subEarly removeAllObjects];
      RTCMediaConstraints *mc = [[RTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];
      [self->_sub answerForConstraints:mc completionHandler:^(RTCSessionDescription *a, NSError *e2) {
        if (!a) return;
        [self->_sub setLocalDescription:a completionHandler:^(NSError *e3) {
          dispatch_async(self->_q, ^{
            [self toBridge:@{@"t" : @"answer", @"sdp" : a.sdp, @"id" : sid ?: @0}];
            self->_subDescribed = YES;
            for (NSString *j in self->_subOwn) [self toBridge:@{@"t" : @"trickle", @"target" : @1, @"candidate" : j}];
            [self->_subOwn removeAllObjects];
          });
        }];
      }];
    });
  }];
}

#pragma mark Receivers

static NSString *CandidateJson(RTCIceCandidate *c) {
  NSDictionary *d = @{@"candidate" : c.sdp, @"sdpMid" : c.sdpMid ?: [NSNull null], @"sdpMLineIndex" : @(c.sdpMLineIndex)};
  return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:d options:0 error:nil]
                               encoding:NSUTF8StringEncoding];
}

- (void)protectReceiver:(RTCRtpReceiver *)r streams:(NSArray<RTCMediaStream *> *)streams {
  NSString *sid = [[streams.firstObject.streamId componentsSeparatedByString:@"|"] firstObject];
  NSString *identity = sid ? _sfuIds[sid] : nil;
  if (!identity) {
    // The participant's update may come a moment later
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), _q, ^{ [self protectReceiver:r streams:streams]; });
    return;
  }
  if ([_protected containsObject:r]) return;
  RTCFrameCryptor *fc = [[RTCFrameCryptor alloc] initWithFactory:_factory rtpReceiver:r participantId:identity
                                                        algorithm:RTCCryptorAlgorithmAesGcm keyProvider:_keys];
  fc.delegate = self;
  fc.enabled = YES;
  [_recvCryptors addObject:fc];
  [_protected addObject:r];
  // Frames decoded are counted on the video receiver: the app also sends audio, and an audio receiver that came
  // second must not take the video's place (it decodes no frames)
  NSString *kind = r.track.kind ?: @"?";
  if ([kind isEqualToString:kRTCMediaStreamTrackKindVideo]) _receivers[identity] = r;
  fprintf(stderr, "receiving %s %s\n", identity.UTF8String, kind.UTF8String);
}

#pragma mark RTCPeerConnectionDelegate

- (void)peerConnection:(RTCPeerConnection *)pc didGenerateIceCandidate:(RTCIceCandidate *)c {
  dispatch_async(_q, ^{
    BOOL sub = pc == self->_sub;
    NSString *j = CandidateJson(c);
    if (sub ? self->_subDescribed : self->_pubDescribed) {
      [self toBridge:@{@"t" : @"trickle", @"target" : sub ? @1 : @0, @"candidate" : j}];
    } else {
      [(sub ? self->_subOwn : self->_pubOwn) addObject:j];
    }
  });
}
- (void)peerConnection:(RTCPeerConnection *)pc didAddReceiver:(RTCRtpReceiver *)r
               streams:(NSArray<RTCMediaStream *> *)streams {
  if (pc != _sub) return;
  dispatch_async(_q, ^{ [self protectReceiver:r streams:streams]; });
}
- (void)peerConnection:(RTCPeerConnection *)pc didChangeSignalingState:(RTCSignalingState)s {}
- (void)peerConnection:(RTCPeerConnection *)pc didAddStream:(RTCMediaStream *)s {}
- (void)peerConnection:(RTCPeerConnection *)pc didRemoveStream:(RTCMediaStream *)s {}
- (void)peerConnectionShouldNegotiate:(RTCPeerConnection *)pc {}
- (void)peerConnection:(RTCPeerConnection *)pc didChangeIceConnectionState:(RTCIceConnectionState)s {
  fprintf(stderr, "%s ice %ld at %ld ms\n", pc == _sub ? "subscriber" : "publisher", (long)s, Ms());
}
- (void)peerConnection:(RTCPeerConnection *)pc didChangeIceGatheringState:(RTCIceGatheringState)s {}
- (void)peerConnection:(RTCPeerConnection *)pc didRemoveIceCandidates:(NSArray<RTCIceCandidate *> *)c {}
- (void)peerConnection:(RTCPeerConnection *)pc didOpenDataChannel:(RTCDataChannel *)d {}

#pragma mark RTCFrameCryptorDelegate

- (void)frameCryptor:(RTCFrameCryptor *)fc didStateChangeWithParticipantId:(NSString *)pid
           withState:(RTCFrameCryptorState)state {
  static const char *names[] = {"new", "ok", "encryption_failed", "decryption_failed", "missing_key", "key_ratcheted",
                                "internal_error"};
  NSString *name = [NSString stringWithUTF8String:state < 7 ? names[state] : "?"];
  @synchronized(_report) {
    [_states addObject:@{@"participant" : pid, @"sender" : @(fc == _sendCryptor), @"state" : name, @"at_ms" : @(Ms())}];
  }
  fprintf(stderr, "cryptor %s %s %s at %ld ms\n", fc == _sendCryptor ? "send" : "recv", pid.UTF8String, name.UTF8String, Ms());
}

#pragma mark The camera: a moving pattern

- (void)startPattern {
  NSDictionary *attrs = @{
    (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    (id)kCVPixelBufferWidthKey : @320,
    (id)kCVPixelBufferHeightKey : @180,
    (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &_pool);
  _capturer = [[RTCVideoCapturer alloc] initWithDelegate:_source];
  _running = YES;
  [NSThread detachNewThreadWithBlock:^{
    double start = Now();
    for (long k = 0; self->_running; k++) {
      double wait = start + k / 15.0 - Now();
      if (wait > 0) usleep((useconds_t)(wait * 1e6));
      CVPixelBufferRef pb = NULL;
      if (CVPixelBufferPoolCreatePixelBuffer(NULL, self->_pool, &pb) != kCVReturnSuccess) continue;
      CVPixelBufferLockBaseAddress(pb, 0);
      uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
      size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
      for (int r = 0; r < 180; r++)
        for (int c = 0; c < 320; c++) y[r * ys + c] = (uint8_t)((r + c + 4 * k) & 0xff);
      uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
      size_t uvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
      for (int r = 0; r < 90; r++) memset(uv + r * uvs, 128, 320);
      CVPixelBufferUnlockBaseAddress(pb, 0);
      RTCCVPixelBuffer *b = [[RTCCVPixelBuffer alloc] initWithPixelBuffer:pb];
      RTCVideoFrame *f = [[RTCVideoFrame alloc] initWithBuffer:b rotation:RTCVideoRotation_0
                                                   timeStampNs:(int64_t)(Now() * 1e9)];
      [self->_source capturer:self->_capturer didCaptureVideoFrame:f];
      CVPixelBufferRelease(pb);
    }
  }];
}

#pragma mark Run

- (int)runWithArgs:(NSDictionary<NSString *, NSString *> *)a {
  _group = a[@"--group"];
  _sfu = a[@"--sfu"];
  _bridgePath = a[@"--bridge"];
  NSString *pw = [[NSString stringWithContentsOfFile:a[@"--password-file"] encoding:NSUTF8StringEncoding error:nil]
      stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  double seconds = [a[@"--seconds"] ?: @"50" doubleValue];
  if (antenna_mobile_start([a[@"--data-dir"] UTF8String], [a[@"--links-dir"] UTF8String],
                           [a[@"--relay"] ?: @"n0" UTF8String], NULL, OnData) != 0) {
    uint8_t buf[512];
    int64_t n = antenna_mobile_last_error(buf, sizeof buf);
    fprintf(stderr, "core: %.*s\n", (int)MIN(n, 512), buf);
    return 1;
  }
  // Unlock, a held owner session, a connection for requests and one for the events
  Conn *first = Hello(nil);
  Send(first, @{@"req" : @{@"cmd" : @"unlock", @"password" : pw}});
  NSDictionary *m = Next(first, 60);
  if (!m[@"ok"]) {
    fprintf(stderr, "unlock: %s\n", m.description.UTF8String);
    return 1;
  }
  // The node closes the connections it had before it unlocked: the session goes on a new one
  first = Hello(nil);
  Send(first, @{@"req" : @{@"cmd" : @"login", @"password" : pw, @"hold" : @YES}});
  NSString *session = nil;
  while (!session && (m = Next(first, 30))) {
    NSDictionary *ev = m[@"event"];
    if ([ev[@"kind"] isEqual:@"session"]) session = ev[@"token"];
  }
  if (!session) return 1;
  gSession = session;
  Conn *events = Hello(session);
  Send(events, @{@"req" : @{@"cmd" : @"subscribe"}});

  for (NSDictionary *g in Request(@{@"cmd" : @"group_list"})[@"groups"]) {
    if ([g[@"name"] isEqual:_group]) {
      _groupId = g[@"group_id"];
      _epoch = [g[@"epoch"] unsignedLongLongValue];
    }
  }
  if (!_groupId) {
    fprintf(stderr, "no group %s\n", _group.UTF8String);
    return 1;
  }
  // Ready: the rig starts the call now
  fprintf(stderr, "READY waiting for the call\n");
  double waitFor = [a[@"--wait"] ?: @"600" doubleValue];
  gT0 = Now();
  NSDictionary *joined = nil;
  while (!joined && Now() - gT0 < waitFor) {
    for (NSDictionary *c in Request(@{@"cmd" : @"group_calls", @"group" : _groupId})[@"calls"]) {
      if ([c[@"running"] boolValue]) _call = c[@"call_id"];
    }
    if (_call) joined = Request(@{@"cmd" : @"group_call_join", @"group" : _groupId, @"call" : _call});
    if (!joined) usleep(300000);
  }
  if (!joined) {
    fprintf(stderr, "no call to join\n");
    return 1;
  }
  gT0 = Now();
  _identity = joined[@"identity"];
  _report[@"identity"] = _identity;
  [self takeCall:joined[@"call"]];
  [_report[@"epochs"] addObject:@(_epoch)];
  [_report[@"epoch_at_ms"] addObject:@0];

  RTCInitializeSSL();
  _factory = [[RTCPeerConnectionFactory alloc] initWithEncoderFactory:[[RTCDefaultVideoEncoderFactory alloc] init]
                                                       decoderFactory:[[RTCDefaultVideoDecoderFactory alloc] init]];
  // The key provider as the app makes it (lib/host/group_call_crypto.dart, groupCallKeyOptions)
  _keys = [[RTCFrameCryptorKeyProvider alloc] initWithRatchetSalt:[@"antenna/sframe/0 libwebrtc" dataUsingEncoding:NSUTF8StringEncoding]
                                                ratchetWindowSize:0
                                                    sharedKeyMode:NO
                                              uncryptedMagicBytes:nil
                                                 failureTolerance:-1
                                                      keyRingSize:16
                                  discardFrameWhenCryptorNotReady:YES
                                           keyDerivationAlgorithm:RTCKeyDerivationAlgorithmHKDF];
  // Fail closed: without this device's own key nothing is published
  if (![self rekey]) {
    [self fail:@"no own key: nothing published"];
    [self writeReport:a[@"--out"]];
    return 2;
  }
  [NSThread detachNewThreadWithBlock:^{
    NSDictionary *line;
    while ((line = Next(events, 3600))) {
      NSDictionary *ev = line[@"event"];
      if (![ev[@"kind"] isEqual:@"group"] || ![ev[@"group_id"] isEqual:self->_groupId]) continue;
      NSDictionary *evc = ev;
      dispatch_async(self->_q, ^{ [self groupEvent:evc]; });
    }
  }];

  RTCConfiguration *cfg = [RTCConfiguration new];
  cfg.sdpSemantics = RTCSdpSemanticsUnifiedPlan;
  cfg.bundlePolicy = RTCBundlePolicyMaxBundle;
  cfg.rtcpMuxPolicy = RTCRtcpMuxPolicyRequire;
  cfg.tcpCandidatePolicy = RTCTcpCandidatePolicyEnabled;
  RTCMediaConstraints *none = [[RTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];
  _sub = [_factory peerConnectionWithConfiguration:cfg constraints:none delegate:self];
  _pub = [_factory peerConnectionWithConfiguration:cfg constraints:none delegate:self];
  [self startBridge:joined[@"token"]];

  _source = [_factory videoSource];
  RTCVideoTrack *track = [_factory videoTrackWithSource:_source trackId:@"camera-mac"];
  _trackId = track.trackId;
  RTCRtpTransceiverInit *init = [RTCRtpTransceiverInit new];
  init.direction = RTCRtpTransceiverDirectionSendOnly;
  init.streamIds = @[ @"mac" ];
  __block RTCRtpTransceiver *tr = nil;
  dispatch_sync(_q, ^{ tr = [self->_pub addTransceiverWithTrack:track init:init]; });
  // H.264 from VideoToolbox first, as the app sends between Apple devices (call_video.dart); the cryptor keeps the
  // first slice's header in the clear and escapes the rest (RBSP)
  NSMutableArray *h264 = [NSMutableArray array], *rest = [NSMutableArray array];
  for (RTCRtpCodecCapability *c in [_factory rtpSenderCapabilitiesForKind:@"video"].codecs) {
    [([c.name isEqualToString:@"H264"] ? h264 : rest) addObject:c];
  }
  NSError *perr = nil;
  if (![tr setCodecPreferences:[h264 arrayByAddingObjectsFromArray:rest] error:&perr]) {
    fprintf(stderr, "codec preferences: %s\n", perr.description.UTF8String);
  }
  // The sender's cryptor exists and is enabled before the offer that carries the track
  _sendCryptor = [[RTCFrameCryptor alloc] initWithFactory:_factory rtpSender:tr.sender participantId:_identity
                                                algorithm:RTCCryptorAlgorithmAesGcm keyProvider:_keys];
  _sendCryptor.delegate = self;
  _sendCryptor.keyIndex = (int)(_epoch % 16);
  // The rig's negative control: the sender's cryptor left off, so its frames go out as they are encoded
  _sendCryptor.enabled = ![a[@"--negative-control-no-cryptor"] isEqual:@"yes"];
  _report[@"sender_cryptor_enabled"] = @(_sendCryptor.enabled);
  [self toBridge:@{@"t" : @"add_track", @"cid" : _trackId}];
  if (dispatch_semaphore_wait(_published, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC))) {
    [self fail:@"the track was not accepted"];
  }
  [self startPattern];
  RTCMediaConstraints *mc = [[RTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];
  [_pub offerForConstraints:mc completionHandler:^(RTCSessionDescription *o, NSError *e) {
    [self->_pub setLocalDescription:o completionHandler:^(NSError *e2) {
      dispatch_async(self->_q, ^{
        [self toBridge:@{@"t" : @"offer", @"sdp" : o.sdp}];
        self->_pubDescribed = YES;
        for (NSString *j in self->_pubOwn) [self toBridge:@{@"t" : @"trickle", @"target" : @0, @"candidate" : j}];
        [self->_pubOwn removeAllObjects];
      });
    }];
  }];
  if (dispatch_semaphore_wait(_answered, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC))) {
    [self fail:@"no answer from the SFU"];
  }
  _report[@"join_ms"] = @(Ms());

  // Each second: frames decoded per sender (a frame decodes only after it decrypted)
  NSMutableDictionary *senders = _report[@"senders"];
  while (Now() - gT0 < seconds) {
    sleep(1);
    __block NSDictionary *recv = nil;
    dispatch_sync(_q, ^{ recv = [self->_receivers copy]; });
    for (NSString *identity in recv) {
      dispatch_semaphore_t done = dispatch_semaphore_create(0);
      __block double decoded = 0;
      [_sub statisticsForReceiver:recv[identity] completionHandler:^(RTCStatisticsReport *rep) {
        for (RTCStatistics *s in rep.statistics.allValues) {
          if ([s.type isEqual:@"inbound-rtp"] && [s.values[@"framesDecoded"] isKindOfClass:[NSNumber class]]) {
            decoded += [(NSNumber *)s.values[@"framesDecoded"] doubleValue];
          }
        }
        dispatch_semaphore_signal(done);
      }];
      dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
      @synchronized(_report) {
        NSMutableDictionary *st = senders[identity];
        if (!st) {
          st = [@{@"decoded" : @0, @"first_decoded_ms" : @0, @"decoded_at_epoch_event" : @-1,
                  @"first_decoded_after_epoch_ms" : @0} mutableCopy];
          senders[identity] = st;
        }
        if (decoded > 0 && [st[@"first_decoded_ms"] longValue] == 0) st[@"first_decoded_ms"] = @(Ms());
        if (_epochAtMs > 0 && [st[@"decoded_at_epoch_event"] doubleValue] < 0) st[@"decoded_at_epoch_event"] = st[@"decoded"];
        if (_epochAtMs > 0 && Ms() - _epochAtMs >= 3000 && !st[@"decoded_3s_after_epoch"]) st[@"decoded_3s_after_epoch"] = @(decoded);
        if (_epochAtMs > 0 && [st[@"first_decoded_after_epoch_ms"] longValue] == 0 &&
            decoded > [st[@"decoded_at_epoch_event"] doubleValue]) {
          st[@"first_decoded_after_epoch_ms"] = @(Ms() - _epochAtMs);
        }
        if (decoded > [st[@"decoded"] doubleValue]) st[@"decoded"] = @(decoded);
      }
    }
  }
  // What the publisher sent (frames encoded, then encrypted by the sender's cryptor)
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  [_pub statisticsWithCompletionHandler:^(RTCStatisticsReport *rep) {
    for (RTCStatistics *s in rep.statistics.allValues) {
      if (![s.type isEqual:@"outbound-rtp"]) continue;
      @synchronized(self->_report) {
        self->_report[@"sent"] = @{@"frames_encoded" : s.values[@"framesEncoded"] ?: @0,
                                   @"frames_sent" : s.values[@"framesSent"] ?: @0,
                                   @"packets_sent" : s.values[@"packetsSent"] ?: @0,
                                   @"bytes_sent" : s.values[@"bytesSent"] ?: @0,
                                   @"encoder" : s.values[@"encoderImplementation"] ?: @""};
      }
    }
    dispatch_semaphore_signal(done);
  }];
  dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
  _running = NO;
  Request(@{@"cmd" : @"group_call_leave", @"group" : _groupId, @"call" : _call});
  [self toBridge:@{@"t" : @"leave"}];
  [_pub close];
  [_sub close];
  [self writeReport:a[@"--out"]];
  antenna_mobile_stop();
  return [_report[@"errors"] count] == 0 ? 0 : 3;
}

- (void)groupEvent:(NSDictionary *)ev {
  NSString *change = ev[@"change"];
  if ([change isEqual:@"call"]) {
    if ([ev[@"call"][@"call_id"] isEqual:_call]) {
      [self takeCall:ev[@"call"]];
      [self rekey];
    }
  } else if ([change isEqual:@"epoch"]) {
    _epoch = [ev[@"epoch"] unsignedLongLongValue];
    _epochAtMs = Ms();
    @synchronized(_report) {
      [_report[@"epochs"] addObject:@(_epoch)];
      [_report[@"epoch_at_ms"] addObject:@(_epochAtMs)];
    }
    for (NSDictionary *c in Request(@{@"cmd" : @"group_calls", @"group" : _groupId})[@"calls"]) {
      if ([c[@"call_id"] isEqual:_call]) {
        [_parts removeAllObjects];
        [self takeCall:c];
      }
    }
    [self rekey];
    fprintf(stderr, "epoch %llu at %ld ms: rekeyed\n", _epoch, _epochAtMs);
    // The previous epoch decrypts for 2 s more, then its keys are overwritten with random ones, as the app's keyring
    // does (GROUP-CALLS-READY §3 rule 3): a removed member's frames stop decoding here
    int old = (int)((_epoch + 15) % 16);
    NSArray *sids = [_sfuIds allValues];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), _q, ^{
      if ((int)(self->_epoch % 16) == old) return;
      for (NSString *sid in sids) {
        uint8_t junk[16];
        arc4random_buf(junk, sizeof junk);
        [self->_keys setKey:[NSData dataWithBytes:junk length:sizeof junk] withIndex:old forParticipant:sid];
      }
      fprintf(stderr, "epoch %llu: the previous epoch's keys dropped at %ld ms\n", self->_epoch, Ms());
      @synchronized(self->_report) {
        self->_report[@"previous_epoch_dropped_at_ms"] = @(Ms());
      }
    });
  } else if ([change isEqual:@"left"]) {
    _report[@"left_at_ms"] = @(Ms());
  }
}

- (void)writeReport:(NSString *)path {
  NSData *d;
  @synchronized(_report) {
    d = [NSJSONSerialization dataWithJSONObject:_report options:NSJSONWritingPrettyPrinted error:nil];
  }
  if (path) [d writeToFile:path atomically:YES];
  else fwrite(d.bytes, 1, d.length, stdout);
}

@end

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    gConns = [NSMutableDictionary dictionary];
    gConnsLock = [NSLock new];
    NSMutableDictionary *a = [NSMutableDictionary dictionary];
    for (int i = 1; i + 1 < argc; i += 2) a[@(argv[i])] = @(argv[i + 1]);
    return [[Member new] runWithArgs:a];
  }
}
