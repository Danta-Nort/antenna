// SPDX-License-Identifier: AGPL-3.0-only
// What a video call sends (CALLS.md §2.6): from capabilities shaped like the iOS WebRTC SDK's, HEVC leads only when
// both an encoder and a decoder exist and it is wanted, then H.264 High; the repair formats stay; the camera asks for
// 1080p at 30 fps as plain numbers (the plugin ignores numeric "ideal" values); a TCP/TLS relay gets the low limits.

import 'package:antenna_desktop/host/call_video.dart';
import 'package:flutter_test/flutter_test.dart';

const _send = <CodecCap>[
  (mimeType: 'video/H264', fmtp: 'level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c33'),
  (mimeType: 'video/H264', fmtp: 'level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e033'),
  (mimeType: 'video/VP8', fmtp: null),
  (mimeType: 'video/rtx', fmtp: null),
  (mimeType: 'video/VP9', fmtp: 'profile-id=0'),
  (mimeType: 'video/AV1', fmtp: 'level-idx=5;profile=0;tier=0'),
  (mimeType: 'video/H265', fmtp: 'level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST'),
  (mimeType: 'video/red', fmtp: null),
  (mimeType: 'video/ulpfec', fmtp: null),
];

List<String> _names(List<CodecCap>? l) => [for (final c in l!) c.mimeType.split('/').last];

void main() {
  test('HEVC first when both sides of this device have it, then H.264 High; repair formats last', () {
    final order = preferredVideoCodecs(_send, _send, (c) => c, hevc: true);
    expect(_names(order), ['H265', 'H264', 'H264', 'VP8', 'VP9', 'AV1', 'rtx', 'red', 'ulpfec']);
    expect(order![1].fmtp, contains('profile-level-id=640c33'), reason: 'High before Constrained Baseline');
  });

  test('no HEVC decoder, or HEVC not wanted: it is left out and H.264 High leads', () {
    final noDecoder = [for (final c in _send) if (c.mimeType != 'video/H265') c];
    expect(_names(preferredVideoCodecs(_send, noDecoder, (c) => c, hevc: true)).first, 'H264');
    final off = preferredVideoCodecs(_send, _send, (c) => c, hevc: false);
    expect(_names(off), isNot(contains('H265')));
    expect(off!.first.fmtp, contains('profile-level-id=640c33'));
  });

  test('a codec this device cannot decode is not offered; nothing to send video with keeps the default', () {
    final recv = [for (final c in _send) if (c.mimeType != 'video/VP9') c];
    expect(_names(preferredVideoCodecs(_send, recv, (c) => c, hevc: true)), isNot(contains('VP9')));
    expect(preferredVideoCodecs(const <CodecCap>[(mimeType: 'video/rtx', fmtp: null)], _send, (c) => c, hevc: true),
        isNull);
  });

  test('the SDP sent: video codecs start at 1 Mbit/s; nothing else changes', () {
    final t = tuneSdp(_sdp);
    expect(t, contains('a=fmtp:96 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST;x-google-start-bitrate=1000\r\n'));
    expect(t, contains('a=rtpmap:98 VP8/90000\r\na=fmtp:98 x-google-start-bitrate=1000\r\n'));
    expect(t, contains('a=fmtp:99 packetization-mode=1;profile-level-id=640c33;x-google-start-bitrate=1000'));
    expect(t, contains('a=fmtp:97 apt=96\r\n'), reason: 'RTX untouched');
    expect(t, contains('a=fingerprint:sha-256 AB:CD\r\n'));
    expect(tuneSdp(t), t, reason: 'tuning twice changes nothing');
  });

  test('the SDP sent: Opus with in-band FEC and DTX', () {
    final t = tuneSdp(_sdp);
    expect(t, contains('a=fmtp:111 minptime=10;useinbandfec=1;usedtx=1\r\n'));
    expect(tuneSdp(_sdp.replaceFirst('a=fmtp:111 minptime=10;useinbandfec=1\r\n', '')),
        contains('a=rtpmap:111 opus/48000/2\r\na=fmtp:111 useinbandfec=1;usedtx=1\r\n'));
  });

  test('fast recovery: a video codec without NACK, PLI or transport-cc is named; HEVC with them is not', () {
    expect(videoCodecsWithoutRecovery(_sdp), ['VP8', 'H264'], reason: 'the fixture gives feedback lines to HEVC only');
    final full = _sdp.replaceAllMapped(RegExp(r'a=rtpmap:(98|99) (\w+)/90000\r\n'),
        (m) => '${m[0]}a=rtcp-fb:${m[1]} transport-cc\r\na=rtcp-fb:${m[1]} nack\r\na=rtcp-fb:${m[1]} nack pli\r\n');
    expect(videoCodecsWithoutRecovery(full), isEmpty);
  });

  test('the camera at 1080p30 as plain numbers; the limits follow the path', () {
    expect(callCameraConstraints['width'], 1920);
    expect(callCameraConstraints['height'], 1080);
    expect(callCameraConstraints['frameRate'], 30);
    expect(videoLimitsFor(protocol: 'udp', relayProtocol: 'udp'), videoLimitsUdp);
    expect(videoLimitsFor(protocol: 'udp'), videoLimitsUdp);
    expect(videoLimitsFor(protocol: 'udp', relayProtocol: 'tls'), videoLimitsTcp);
    expect(videoLimitsFor(protocol: 'tcp'), videoLimitsTcp);
    expect(videoLimitsUdp.maxBitrate, 3500000);
    expect(videoLimitsTcp.scaleDown, 3.0);
  });
}

const _sdp = 'v=0\r\n'
    'a=fingerprint:sha-256 AB:CD\r\n'
    'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n'
    'a=rtpmap:111 opus/48000/2\r\n'
    'a=fmtp:111 minptime=10;useinbandfec=1\r\n'
    'm=video 9 UDP/TLS/RTP/SAVPF 96 97 98 99\r\n'
    'a=rtpmap:96 H265/90000\r\n'
    'a=rtcp-fb:96 goog-remb\r\n'
    'a=rtcp-fb:96 transport-cc\r\n'
    'a=rtcp-fb:96 nack\r\n'
    'a=rtcp-fb:96 nack pli\r\n'
    'a=fmtp:96 level-id=180;profile-id=1;tier-flag=0;tx-mode=SRST\r\n'
    'a=rtpmap:97 rtx/90000\r\n'
    'a=fmtp:97 apt=96\r\n'
    'a=rtpmap:98 VP8/90000\r\n'
    'a=rtpmap:99 H264/90000\r\n'
    'a=fmtp:99 packetization-mode=1;profile-level-id=640c33\r\n';
