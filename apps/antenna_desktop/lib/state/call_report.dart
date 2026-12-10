// SPDX-License-Identifier: AGPL-3.0-only
// What a call did, for the report a person can send after a call that did not connect (CALLS.md §2.9). The relay keeps
// no logs on purpose, so this is the only account of a failed call: the times of its steps, who ended it, whether the
// offer reached the contact's device, and the kinds of network paths WebRTC found and tried.
//
// Privacy is by construction: everything here is a number, a time or a word from a closed list. A candidate, a stats
// report or a device fact is read field by field and only the allowed words are kept, so no address, port, relay name,
// credential, key, contact name or message can reach the text, whatever the input holds
// (test/widget/call_report_test.dart).

import 'dart:io' show Platform;

import '../protocol/x_control.dart';
import '../version.dart';

/// The candidate types of RFC 8445 and the transports of RFC 8839.
const _types = {'host', 'srflx', 'prflx', 'relay'};
const _transports = {'udp', 'tcp', 'tls'};

/// One end of a network path, as kinds only: `relay/udp via tls`.
String _kind(Object? type, Object? protocol, [Object? relayProtocol]) {
  final t = _types.contains(type) ? type! : 'other';
  final p = _transports.contains(protocol) ? protocol! : 'other';
  final r = relayProtocol;
  return t == 'relay' && _transports.contains(r) ? '$t/$p via $r' : '$t/$p';
}

/// The kind of an ICE candidate line (RFC 8839 §5.1: foundation, component, transport, priority, address, port, `typ`
/// and the type): only the transport and the type are read.
String candidateKind(String line) {
  final f = line.trim().split(RegExp(r'\s+'));
  final typ = f.indexOf('typ');
  return _kind(typ >= 0 && typ + 1 < f.length ? f[typ + 1] : null, f.length > 2 ? f[2].toLowerCase() : null);
}

/// The network path of a call from WebRTC's statistics (`getStats`), kinds and counts only.
final class CallPathFacts {
  const CallPathFacts({
    this.local = const {},
    this.remote = const {},
    this.pairs = const {},
    this.selected,
    this.rttMs,
    this.bytesSent,
    this.bytesReceived,
    this.network,
    this.earlierAtMs,
    this.media = const {},
  });

  /// From the reports of `RTCPeerConnection.getStats()`: their `type` and `values`; every other field is ignored.
  factory CallPathFacts.fromStats(Iterable<({String id, String type, Map<Object?, Object?> values})> reports) {
    final byId = {for (final r in reports) r.id: r};
    final local = <String, int>{};
    final remote = <String, int>{};
    final pairs = <String, int>{};
    String? network;
    String? selectedId;
    int? sent;
    int? received;
    final rtp = <({String key, Map<Object?, Object?> v})>[];
    for (final r in reports) {
      final v = r.values;
      switch (r.type) {
        case 'outbound-rtp' || 'inbound-rtp':
          final kind = v['kind'] ?? v['mediaType'];
          if (kind == 'audio' || kind == 'video') {
            rtp.add((key: '$kind ${r.type == 'outbound-rtp' ? 'sent' : 'received'}', v: v));
          }
        case 'local-candidate':
          final k = _kind(v['candidateType'], v['protocol'], v['relayProtocol']);
          local[k] = (local[k] ?? 0) + 1;
          final n = v['networkType'];
          if (network == null && _networks.contains(n)) network = n! as String;
        case 'remote-candidate':
          final k = _kind(v['candidateType'], v['protocol']);
          remote[k] = (remote[k] ?? 0) + 1;
        case 'candidate-pair':
          final s = _pairStates.contains(v['state']) ? v['state']! as String : 'other';
          pairs[s] = (pairs[s] ?? 0) + 1;
          if (selectedId == null && v['nominated'] == true && v['state'] == 'succeeded') selectedId = r.id;
        case 'transport':
          final id = v['selectedCandidatePairId'];
          if (id is String && id.isNotEmpty) selectedId = id;
          if (v['bytesSent'] case final num n) sent = n.toInt();
          if (v['bytesReceived'] case final num n) received = n.toInt();
      }
    }
    final pair = byId[selectedId]?.values;
    String? selected;
    int? rtt;
    if (pair != null) {
      final l = byId[pair['localCandidateId']]?.values ?? const {};
      final rm = byId[pair['remoteCandidateId']]?.values ?? const {};
      selected = '${_kind(l['candidateType'], l['protocol'], l['relayProtocol'])} → '
          '${_kind(rm['candidateType'], rm['protocol'])}';
      if (pair['currentRoundTripTime'] case final num t) rtt = (t * 1000).round();
    }
    final media = <String, RtpFacts>{};
    for (final (:key, :v) in rtp) {
      final out = key.endsWith('sent');
      final mime = byId[v['codecId']]?.values['mimeType'];
      final name = mime is String ? mime.split('/').last : null;
      final prev = media[key];
      media[key] = RtpFacts(
        codec: _codecs.firstWhere((c) => c.toLowerCase() == name?.toLowerCase(),
            orElse: () => name == null ? (prev?.codec ?? '') : 'other'),
        bytes: (prev?.bytes ?? 0) + _int(v[out ? 'bytesSent' : 'bytesReceived']),
        frames: (prev?.frames ?? 0) + _int(v[out ? 'framesSent' : 'framesDecoded']),
        width: _int(v['frameWidth']) > (prev?.width ?? 0) ? _int(v['frameWidth']) : prev?.width ?? 0,
        height: _int(v['frameHeight']) > (prev?.height ?? 0) ? _int(v['frameHeight']) : prev?.height ?? 0,
        freezes: (prev?.freezes ?? 0) + _int(v['freezeCount']),
        freezeSeconds: (prev?.freezeSeconds ?? 0) + _num(v['totalFreezesDuration']),
        concealed: (prev?.concealed ?? 0) + _int(v['concealedSamples']),
        samples: (prev?.samples ?? 0) + _int(v['totalSamplesReceived']),
        limit: const {'none', 'cpu', 'bandwidth', 'other'}.contains(v['qualityLimitationReason'])
            ? v['qualityLimitationReason']! as String
            : prev?.limit,
        qpSum: (prev?.qpSum ?? 0) + (v['qpSum'] is num ? _int(v['qpSum']) : 0),
        qpFrames: (prev?.qpFrames ?? 0) +
            (v['qpSum'] is num ? _int(v[out ? 'framesEncoded' : 'framesDecoded']) : 0),
      );
    }
    return CallPathFacts(
        local: local,
        remote: remote,
        pairs: pairs,
        selected: selected,
        rttMs: rtt,
        bytesSent: sent,
        bytesReceived: received,
        network: network,
        media: media);
  }

  static const _codecs = ['H264', 'H265', 'VP8', 'VP9', 'AV1', 'opus', 'G722', 'PCMU', 'PCMA', 'red'];
  static int _int(Object? n) => n is num && n.isFinite && n >= 0 ? n.toInt() : 0;
  static double _num(Object? n) => n is num && n.isFinite && n >= 0 ? n.toDouble() : 0;

  static const _networks = {'wifi', 'cellular', 'ethernet', 'vpn', 'loopback', 'unknown'};
  static const _pairStates = {'frozen', 'waiting', 'in-progress', 'succeeded', 'failed'};

  /// This device's candidates by kind, with the relay's own protocol (`relay/udp via tls`).
  final Map<String, int> local;

  /// The contact's candidates WebRTC knows, by kind.
  final Map<String, int> remote;

  /// Candidate pairs by ICE check state.
  final Map<String, int> pairs;

  /// The pair in use, `local → remote` kinds; `null` before one works.
  final String? selected;
  final int? rttMs;
  final int? bytesSent;
  final int? bytesReceived;

  /// The network of this device's candidates as libwebrtc names it (`wifi`, `cellular`, …).
  final String? network;

  /// The path's kinds come from a snapshot taken this many ms after the call's start ([withEarlier]).
  final int? earlierAtMs;

  /// The media by direction and kind (`video sent`, `video received`, `audio sent`, `audio received`), from
  /// `outbound-rtp` and `inbound-rtp`: counters only, so they hold at the end of a call whose path died.
  final Map<String, RtpFacts> media;

  /// These facts, with the path's kinds from [earlier] (a snapshot taken while the path worked or as it dropped) when
  /// these have no pairs. libwebrtc reports the contact's candidates only through candidate pairs, and it deletes a
  /// pair once its checks time out: stats read at the end of a call whose path died show this device's candidates and
  /// the transport's bytes, but no pair, no remote candidate and no selected pair (the 2026-12-01 reports). The bytes
  /// stay the end's (they only grow).
  CallPathFacts withEarlier(CallPathFacts? earlier, int? atMs) {
    if (earlier == null || pairs.isNotEmpty || earlier.pairs.isEmpty) return this;
    return CallPathFacts(
        local: local.isEmpty ? earlier.local : local,
        remote: earlier.remote,
        pairs: earlier.pairs,
        selected: earlier.selected,
        rttMs: earlier.rttMs,
        bytesSent: bytesSent ?? earlier.bytesSent,
        bytesReceived: bytesReceived ?? earlier.bytesReceived,
        network: network ?? earlier.network,
        earlierAtMs: atMs,
        media: media.isEmpty ? earlier.media : media);
  }
}

/// One direction of one kind of media over the call, from WebRTC's `outbound-rtp` or `inbound-rtp`: counters, the
/// codec's name from a closed list, the last frame size and the encoder's limitation from a closed list.
final class RtpFacts {
  const RtpFacts({
    required this.codec,
    required this.bytes,
    required this.frames,
    required this.width,
    required this.height,
    required this.freezes,
    required this.freezeSeconds,
    required this.concealed,
    required this.samples,
    this.limit,
    this.qpSum = 0,
    this.qpFrames = 0,
  });

  /// `H264`, `H265`, `VP8`, `opus`…, `other`, or empty when not known.
  final String codec;
  final int bytes;

  /// Frames sent (`framesSent`) or decoded (`framesDecoded`); 0 for audio.
  final int frames;

  /// The last frame's size.
  final int width;
  final int height;

  /// Received video: `freezeCount` and `totalFreezesDuration` (s).
  final int freezes;
  final double freezeSeconds;

  /// Received audio: `concealedSamples` and `totalSamplesReceived`.
  final int concealed;
  final int samples;

  /// Sent video: `qualityLimitationReason` (`none`, `cpu`, `bandwidth`, `other`).
  final String? limit;

  /// Video: the sum of the frames' quantizers (`qpSum`) and the frames it covers (`framesEncoded` sent,
  /// `framesDecoded` received). The average says how coarse the picture was: from about 35 blocks show (CALLS.md
  /// §2.14).
  final int qpSum;
  final int qpFrames;

  /// The report's line for [seconds] of media, numbers only.
  String line(String key, double seconds) {
    String one(double x) => x.toStringAsFixed(1);
    final video = key.startsWith('video');
    return [
      '$key: ${codec.isEmpty ? 'unknown' : codec}',
      if (video && width > 0) '${width}x$height at the end',
      if (video && seconds > 0) '${one(frames / seconds)} fps',
      if (seconds > 0) '${(bytes * 8 / seconds / 1000).round()} kbit/s',
      if (video && qpFrames > 0) 'avg QP ${one(qpSum / qpFrames)}',
      if (limit != null) 'limited by $limit',
      if (key == 'video received' && seconds > 0)
        'freezes ${one(freezes / seconds * 60)}/min (${one(freezeSeconds)} s in all)',
      if (key == 'audio received' && samples > 0) 'concealed ${one(concealed * 100 / samples)} %',
    ].join(', ');
  }
}

/// A peer that can say what its network path did ([CallPathFacts]); the app's WebRTC peer is one.
abstract interface class CallPeerFacts {
  Future<CallPathFacts> pathFacts();
}

/// Who ended a call, for the report.
enum CallEndedBy {
  /// The person on this device (End, Decline).
  person,

  /// The system's call screen (CallKit's End, or CallKit resetting its calls).
  system,

  /// The daemon: the contact hung up, the ring timed out, or a step could not reach the contact.
  daemon,

  /// The media path failed (WebRTC's `failed`).
  path,

  /// The app itself (no relay, the microphone refused, an error setting the call up).
  app,
}

/// The facts of one call as it runs, for [callReport]: times relative to its start, kinds and counts.
class CallTrace {
  CallTrace() : startedAt = DateTime.now().toUtc();

  final DateTime startedAt;
  final Stopwatch _clock = Stopwatch()..start();

  /// Steps by name, ms after the start; the first time of each.
  final Map<String, int> marks = {};

  /// This device's candidates sent to the contact, and the contact's received, by kind.
  final Map<String, int> sent = {};
  final Map<String, int> received = {};

  /// The relays WebRTC was given, as `scheme/transport` (`turns/tcp`), never their names.
  final List<String> relays = [];

  /// Outgoing: the contact's device took the offer (`call_start` answered); `false`: it did not, [startError] says
  /// why; `null`: not known (still sending, or an incoming call).
  bool? offerReached;

  /// The control error code of a `call_start` that failed (`network`, `busy`, `unknown_command`).
  String? startError;
  CallEndedBy? endedBy;

  /// ICE restarts this side offered after the path dropped mid-call.
  int iceRestarts = 0;
  CallPathFacts? path;

  /// The last stats snapshot that still had candidate pairs, and when it was taken (ms after the start).
  CallPathFacts? lastPath;
  int? lastPathMs;

  /// Keeps [f] as the last known path when it has pairs (see [CallPathFacts.withEarlier]).
  void keepPath(CallPathFacts f) {
    if (f.pairs.isEmpty) return;
    lastPath = f;
    lastPathMs = _clock.elapsedMilliseconds;
  }

  void mark(String step) => marks.putIfAbsent(step, () => _clock.elapsedMilliseconds);

  /// Seconds from the path's first connect to the end (or now): what the media rates are averaged over.
  double get mediaSeconds {
    final from = marks['path_connected'];
    if (from == null) return 0;
    final to = marks['ended'] ?? _clock.elapsedMilliseconds;
    return to > from ? (to - from) / 1000 : 0;
  }

  void countSent(CallCandidate c) => _count(sent, candidateKind(c.candidate));
  void countReceived(CallCandidate c) => _count(received, candidateKind(c.candidate));

  void setRelays(List<IceServer> servers) {
    relays
      ..clear()
      ..addAll([for (final s in servers) for (final u in s.urls) relayKind(u)]);
  }

  static void _count(Map<String, int> m, String k) => m[k] = (m[k] ?? 0) + 1;
}

/// A relay URL as its kind only: `turn/udp`, `turns/tcp`, `stun/udp` (RFC 7064, RFC 7065); the host is dropped.
String relayKind(String url) {
  final scheme = url.split(':').first.toLowerCase();
  final s = const {'turn', 'turns', 'stun', 'stuns'}.contains(scheme) ? scheme : 'other';
  final t = RegExp(r'transport=(udp|tcp)', caseSensitive: false).firstMatch(url)?.group(1)?.toLowerCase();
  return '$s/${t ?? (s.endsWith('s') ? 'tcp' : 'udp')}';
}

/// The device's facts from the platform (`CallSystem.facts`), each kept only in its allowed shape.
Map<String, String> safeDeviceFacts(Map<String, String> raw) {
  final out = <String, String>{};
  void keep(String key, RegExp shape) {
    final v = raw[key];
    if (v != null && shape.hasMatch(v)) out[key] = v;
  }

  keep('build', RegExp(r'^\d{1,12}$'));
  keep('os', RegExp(r'^(iOS|iPadOS|macOS|Android) \d{1,3}(\.\d{1,3}){0,2}$'));
  keep(
      'device',
      (raw['os'] ?? '').startsWith('Android ')
          ? _androidDevice
          : RegExp(r'^(iPhone|iPad|iPod|Mac|arm|x86_)[A-Za-z0-9_]{0,10}(,\d{1,3})?$'));
  keep('network', RegExp(r'^(wifi|cellular|wired|other|none)( low-data)?$'));
  return out;
}

/// An Android phone's make and model (CallFacts.kt, "Google Pixel 8", "samsung SM-S918B"): the make from the phone
/// makers' list and a model of a model's characters (a dot only before digits, "Nokia 7.2"), so neither a person's
/// name nor an address or a host name passes as a make and model.
final _androidDevice = RegExp(
    r'^(?=.{1,48}$)(google|samsung|xiaomi|redmi|poco|oneplus|oppo|vivo|realme|motorola|lenovo|honor|huawei|nothing|'
    r'sony|asus|nokia|hmd global|fairphone|zte|nubia|tecno|infinix|itel|tcl|alcatel|sharp|fujitsu|kyocera|lge|meizu|'
    r'blackview|ulefone|oukitel|doogee|cat|crosscall|unihertz|teracube|murena) '
    r'[A-Za-z0-9_+()-]{1,24}(\.\d{1,3})?( [A-Za-z0-9_+()-]{1,12}(\.\d{1,3})?){0,3}$',
    caseSensitive: false);

/// This computer's system, when there is no platform channel to ask (the window): name and version digits. Not on
/// Android: Dart reports the Linux kernel's version there (`uname`), not Android's; the phone's own facts say it.
Map<String, String> computerFacts({String? system, String? version}) {
  final os = system ?? Platform.operatingSystem;
  final v = RegExp(r'\d{1,3}(\.\d{1,3}){0,2}').firstMatch(version ?? Platform.operatingSystemVersion)?.group(0) ?? '';
  final name = switch (os) { 'macos' => 'macOS', 'ios' => 'iOS', _ => '' };
  return name.isEmpty || v.isEmpty ? const {} : {'os': '$name $v'};
}

/// The report's text: technical lines in English (a log, not the interface), with nothing that identifies a person,
/// a device's address or a relay. [reason]: how the call ended; [callId]: only its first 8 hex digits are shown, so the
/// two sides' reports of one call can be put together.
String callReport({
  required CallTrace trace,
  required bool outgoing,
  required bool video,
  required bool relayOnly,
  required String reason,
  required String? callId,
  required Map<String, String> device,
}) {
  final d = safeDeviceFacts(device);
  final t = trace.startedAt;
  String two(int n) => n.toString().padLeft(2, '0');
  String pairs(Iterable<MapEntry<String, int>> es) => es.map((e) => '${e.key} ${e.value}').join(', ');
  String counts(Map<String, int> m) =>
      m.isEmpty ? 'none' : pairs(m.entries.toList()..sort((a, b) => a.key.compareTo(b.key)));
  final ref = callId != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(callId) ? callId.substring(0, 8) : 'none';
  final reached = !outgoing
      ? 'n/a (incoming)'
      : switch (trace.offerReached) {
          true => 'yes',
          false => 'no${trace.startError != null ? ' (${_word(trace.startError!)})' : ''}',
          null => 'not confirmed',
        };
  final p = trace.path;
  return [
    'format: 1',
    'app: $appVersion (build ${d['build'] ?? 'unknown'}, ${_word(appCommit)})',
    'system: ${d['os'] ?? 'unknown'}${d['device'] != null ? ', ${d['device']}' : ''}',
    'network: ${d['network'] ?? p?.network ?? 'unknown'}',
    'call: ${outgoing ? 'outgoing' : 'incoming'} ${video ? 'video' : 'voice'}, ref $ref, '
        'started ${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)} UTC',
    'ended: ${_word(reason)} (by ${trace.endedBy?.name ?? 'unknown'})',
    'offer reached the contact: $reached',
    'relay only: ${relayOnly ? 'yes' : 'no'}',
    'relays given: ${trace.relays.isEmpty ? 'none' : trace.relays.join(', ')}',
    'steps (ms after start): ${trace.marks.isEmpty ? 'none' : pairs(trace.marks.entries)}',
    if (trace.iceRestarts > 0) 'ice restarts: ${trace.iceRestarts}',
    'candidates sent: ${counts(trace.sent)}',
    'candidates received: ${counts(trace.received)}',
    if (p != null) ...[
      'local candidates (stats): ${counts(p.local)}',
      'remote candidates (stats): ${counts(p.remote)}',
      'pairs: ${counts(p.pairs)}',
      'selected pair: ${p.selected ?? 'none'}${p.rttMs != null ? ', rtt ${p.rttMs} ms' : ''}',
      if (p.earlierAtMs != null) 'path stats from: ${p.earlierAtMs} ms (the pairs were gone at the end)',
      'bytes: sent ${p.bytesSent ?? 0}, received ${p.bytesReceived ?? 0}',
      if (p.media.isNotEmpty) ...[
        'media time: ${trace.mediaSeconds.round()} s connected',
        for (final k in const ['video sent', 'video received', 'audio sent', 'audio received'])
          if (p.media[k] case final m?) m.line(k, trace.mediaSeconds),
      ],
    ] else
      'stats: none (no media path was opened)',
  ].join('\n');
}

/// A code word as it is (`no_answer`, `network`), or `other`: error codes and reasons are short ASCII words.
String _word(String s) => RegExp(r'^[a-z0-9_]{1,32}$').hasMatch(s) ? s : 'other';
