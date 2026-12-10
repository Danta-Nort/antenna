// SPDX-License-Identifier: AGPL-3.0-only
// What a video call sends (CALLS.md §2.6): the codec order, the camera format and the encoder's limits. Pure Dart, so
// the choices are tested without a device; webrtc_call.dart applies them through flutter_webrtc.
//
// The bar is FaceTime: a dip softens the picture, never breaks it into blocks. Hardware H.264 High in VideoToolbox's
// low-latency mode, tuned in the vendored plugin (AntennaVideoEncoder: an earlier step down and a cap on each frame's
// QP; docs/research/facetime-video.md); the front camera's own 1080p at 30 fps with no scaling; up to 3.5 Mbit/s on
// UDP, where libwebrtc's congestion control (GCC with transport-cc) brings it down within a second or two on a worse
// link. On a TURN-over-TCP/TLS path the TCP queue would hold audio behind video (head-of-line blocking), so video stays
// at 360p and 500 kbit/s there.

/// Hardware HEVC first between two iPhones: off since the 2026-12-01 bench (docs/research/facetime-video.md). The
/// WebRTC SDK runs HEVC without VideoToolbox's low-latency rate control, and it measured blockier than the tuned H.264
/// on every link (61 % of frames above QP 37 at 3 Mbit/s, against none). A build can turn it on
/// (`--dart-define=ANTENNA_CALL_HEVC=true`) to compare.
const callHevc = bool.fromEnvironment('ANTENNA_CALL_HEVC', defaultValue: false);

/// The camera request: the front camera's native 1080p format at 30 fps. The iOS and macOS plugin reads a width,
/// height and frame rate given as plain numbers (or `{"ideal": "<digits>"}` strings); `{"ideal": 1280}` as a number is
/// silently ignored, and the camera then opens at its smallest multi-camera format (the cause of the soft picture in
/// the first family builds).
const Map<String, Object> callCameraConstraints = {
  'facingMode': 'user',
  'width': 1920,
  'height': 1080,
  'frameRate': 30,
};

/// The encoder's limits for the path in use. libwebrtc's congestion control moves the rate between the start
/// ([videoStartKbps]) and the max within a second or two; `balanced` degradation then lowers frame rate and
/// resolution together, as FaceTime does, so a worse link softens the picture and never turns it into a slideshow.
typedef VideoLimits = ({int maxBitrate, double scaleDown, int maxFramerate});

/// A UDP path (direct or a TURN relay over UDP): full resolution, up to 3.5 Mbit/s.
const VideoLimits videoLimitsUdp = (maxBitrate: 3500000, scaleDown: 1.0, maxFramerate: 30);

/// A TURN-over-TCP/TLS path: 360p from the 1080p camera and 500 kbit/s, so audio never waits behind video.
const VideoLimits videoLimitsTcp = (maxBitrate: 500000, scaleDown: 3.0, maxFramerate: 30);

/// The limits for a path whose local candidate has [protocol] and, for a relay, [relayProtocol] (WebRTC stats).
VideoLimits videoLimitsFor({Object? protocol, Object? relayProtocol}) =>
    protocol == 'tcp' || relayProtocol == 'tcp' || relayProtocol == 'tls' ? videoLimitsTcp : videoLimitsUdp;

/// A codec of libwebrtc's capabilities: its MIME type (`video/H264`) and fmtp line.
typedef CodecCap = ({String mimeType, String? fmtp});

/// libwebrtc's video codecs in the order this side prefers, for `RTCRtpTransceiver.setCodecPreferences`: from [send]
/// (the encoders), only those [recv] also has (the decoders), so every entry is valid in both directions. HEVC leads
/// when [hevc] and both an encoder and a decoder exist (otherwise it is left out, so it is never picked against this
/// side's wish), then H.264 High, then the other H.264 profiles, VP8, VP9, AV1, and the repair formats (RTX, RED,
/// FEC) last, in their own order. `null` when nothing would be left to send video with: keep libwebrtc's default.
List<T>? preferredVideoCodecs<T>(List<T> send, List<T> recv, CodecCap Function(T) cap, {required bool hevc}) {
  String name(T c) => cap(c).mimeType.split('/').last.toUpperCase();
  final recvKeys = {for (final c in recv) '${name(c)} ${cap(c).fmtp ?? ''}'};
  final recvNames = {for (final c in recv) name(c)};
  final hevcBoth = hevc && send.any((c) => name(c) == 'H265') && recvNames.contains('H265');
  int rank(T c) {
    final fmtp = cap(c).fmtp ?? '';
    final high = RegExp(r'profile-level-id=64', caseSensitive: false).hasMatch(fmtp);
    final mode1 = fmtp.contains('packetization-mode=1');
    return switch (name(c)) {
      'H265' => 0,
      'H264' when high && mode1 => 1,
      'H264' when high => 2,
      'H264' when mode1 => 3,
      'H264' => 4,
      'VP8' => 5,
      'VP9' => 6,
      'AV1' => 7,
      'RTX' || 'RED' || 'ULPFEC' || 'FLEXFEC-03' => 9,
      _ => 8,
    };
  }

  final kept = <T>[
    for (final c in send)
      if (name(c) == 'H265' ? hevcBoth : recvKeys.contains('${name(c)} ${cap(c).fmtp ?? ''}')) c,
  ];
  if (!kept.any((c) => rank(c) <= 7)) return null;
  final order = [for (var i = 0; i < kept.length; i++) i]..sort((a, b) {
      final r = rank(kept[a]).compareTo(rank(kept[b]));
      return r != 0 ? r : a.compareTo(b);
    });
  return [for (final i in order) kept[i]];
}

/// The bitrate video starts at before libwebrtc's estimate (GCC with transport-cc) has measured the path, kbit/s.
/// libwebrtc's own start is 300 kbit/s; 1 Mbit/s gives a sharp first second on any working link and the estimate
/// moves within a second either way.
const videoStartKbps = 1000;

/// The SDP this side sends, tuned for how the contact sends to it (libwebrtc reads a codec's `x-google-*` and Opus
/// parameters from the remote description, so each side states them for the other). This side's own description is
/// set unchanged. Video codecs start at [videoStartKbps]; Opus is asked for in-band FEC (a lost packet is rebuilt from
/// the next one) and DTX (near-silence costs almost nothing, leaving the link to speech and the picture). Only `a=fmtp` lines of known codecs are touched; every other
/// line, the fingerprint and the candidates included, passes as it is.
String tuneSdp(String sdp) {
  final eol = sdp.contains('\r\n') ? '\r\n' : '\n';
  final lines = sdp.split(eol);
  final out = <String>[];
  var section = <String>[];
  void flush() {
    out.addAll(_tuneSection(section));
    section = [];
  }

  for (final l in lines) {
    if (l.startsWith('m=')) flush();
    section.add(l);
  }
  flush();
  return out.join(eol);
}

const _videoCodecs = {'H264', 'H265', 'VP8', 'VP9', 'AV1'};

List<String> _tuneSection(List<String> lines) {
  final video = lines.isNotEmpty && lines.first.startsWith('m=video');
  final audio = lines.isNotEmpty && lines.first.startsWith('m=audio');
  if (!video && !audio) return lines;
  final names = <String, String>{};
  for (final l in lines) {
    final m = RegExp(r'^a=rtpmap:(\d+) ([^/\s]+)/').firstMatch(l);
    if (m != null) names[m.group(1)!] = m.group(2)!.toUpperCase();
  }
  if (audio) {
    return _withFmtp(lines, {
      for (final e in names.entries)
        if (e.value == 'OPUS') e.key: 'useinbandfec=1;usedtx=1',
    });
  }
  final want = {
    for (final e in names.entries)
      if (_videoCodecs.contains(e.value)) e.key: 'x-google-start-bitrate=$videoStartKbps',
  };
  return _withFmtp(lines, want);
}

/// [lines] with each payload type of [want] carrying its parameters: added to its `a=fmtp` line, or a new line after
/// its `a=rtpmap`. A parameter the line already names keeps its value.
List<String> _withFmtp(List<String> lines, Map<String, String> want) {
  final out = <String>[];
  final done = <String>{};
  for (final l in lines) {
    final f = RegExp(r'^a=fmtp:(\d+) (.*)$').firstMatch(l);
    if (f != null && want.containsKey(f.group(1))) {
      final pt = f.group(1)!;
      var params = f.group(2)!;
      for (final p in want[pt]!.split(';')) {
        final key = p.split('=').first;
        if (!params.split(';').any((q) => q.trim().split('=').first == key)) params = '$params;$p';
      }
      out.add('a=fmtp:$pt $params');
      done.add(pt);
      continue;
    }
    out.add(l);
  }
  // Payload types without an fmtp line get one right after their rtpmap.
  final result = <String>[];
  for (final l in out) {
    result.add(l);
    final m = RegExp(r'^a=rtpmap:(\d+) ').firstMatch(l);
    if (m != null && want.containsKey(m.group(1)) && !done.contains(m.group(1))) {
      result.add('a=fmtp:${m.group(1)} ${want[m.group(1)]}');
    }
  }
  return result;
}

/// Video codecs of [sdp] whose `a=rtcp-fb` lines lack what fast recovery needs: `nack` (lost packets sent again),
/// `nack pli` (a keyframe on a broken picture) and `transport-cc` (the congestion control). libwebrtc adds them to every
/// video codec its factories list, HEVC included (the video engine adds its default feedback to each); this checks it
/// on every SDP this side sends, logged as codec names only.
List<String> videoCodecsWithoutRecovery(String sdp) {
  final names = <String, String>{};
  final fb = <String, Set<String>>{};
  var video = false;
  for (final l in sdp.split(RegExp(r'\r?\n'))) {
    if (l.startsWith('m=')) video = l.startsWith('m=video');
    if (!video) continue;
    final m = RegExp(r'^a=rtpmap:(\d+) ([^/\s]+)/').firstMatch(l);
    if (m != null) names[m.group(1)!] = m.group(2)!.toUpperCase();
    final f = RegExp(r'^a=rtcp-fb:(\d+) (.+)$').firstMatch(l);
    if (f != null) (fb[f.group(1)!] ??= {}).add(f.group(2)!.trim());
  }
  return [
    for (final e in names.entries)
      if (_videoCodecs.contains(e.value) &&
          !(fb[e.key] ?? const {}).containsAll(const {'nack', 'nack pli', 'transport-cc'}))
        e.value,
  ];
}
