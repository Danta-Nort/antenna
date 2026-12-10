// SPDX-License-Identifier: AGPL-3.0-only
// The signalling connection to a group call's SFU (LiveKit, protocol 16; D-210): one WebSocket per join, protobuf
// frames each way. The subset a group call needs: the join, the publisher's offer and the SFU's answer, the SFU's
// offer for the subscriber connection and its answer, trickle ICE for both, adding a track, muting it, the pings that
// keep the connection, the token the SFU renews, and leaving. Pure Dart (dart:io's WebSocket), no Flutter.
//
// What goes to the SFU: the join token (one room, one random identity), SDPs, ICE candidates, track IDs and kinds. No
// name, no member ID, no key: the frames themselves are encrypted before they leave the device (D-202, D-210).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'errors.dart';
import 'sfu_proto.dart';

/// LiveKit's signalling protocol version this client speaks.
const sfuProtocol = 16;

/// Which of the SFU's two peer connections a description or candidate is for.
enum SfuTarget { publisher, subscriber }

/// Track kinds (`TrackType`).
enum SfuTrackType { audio, video }

/// One track of a participant as the SFU lists it.
final class SfuTrack {
  const SfuTrack({required this.sid, required this.type, required this.muted});
  factory SfuTrack._from(PbMessage m) =>
      SfuTrack(sid: m.string(1), type: m.int64(2) == 1 ? SfuTrackType.video : SfuTrackType.audio, muted: m.boolean(4));
  final String sid;
  final SfuTrackType type;
  final bool muted;
}

/// A participant as the SFU knows it: its SFU-assigned [sid] (the stream IDs of its tracks start with it) and the
/// [identity] of its join token (the random identity of the group call's `join`).
final class SfuParticipant {
  const SfuParticipant({required this.sid, required this.identity, required this.disconnected, this.tracks = const []});
  factory SfuParticipant._from(PbMessage m) => SfuParticipant(
        sid: m.string(1),
        identity: m.string(2),
        disconnected: m.int64(3) == 3,
        tracks: [for (final t in m.messages(4)) SfuTrack._from(t)],
      );
  final String sid;
  final String identity;
  final bool disconnected;
  final List<SfuTrack> tracks;
}

/// A message from the SFU.
sealed class SfuResponse {
  const SfuResponse();

  /// Decodes one `SignalResponse`; a kind this client does not use is [SfuOther].
  factory SfuResponse.decode(List<int> bytes) {
    final m = PbMessage.parse(bytes);
    if (m.message(1) case final j?) {
      return SfuJoin(
        participant: SfuParticipant._from(j.message(2) ?? PbMessage.parse(const [])),
        others: [for (final p in j.messages(3)) SfuParticipant._from(p)],
        subscriberPrimary: j.boolean(6),
        pingTimeout: j.int64(10),
        pingInterval: j.int64(11),
      );
    }
    if (m.message(2) case final a?) return SfuDescription(SfuTarget.publisher, 'answer', a.string(2), a.int64(3));
    if (m.message(3) case final o?) return SfuDescription(SfuTarget.subscriber, 'offer', o.string(2), o.int64(3));
    if (m.message(4) case final t?) {
      return SfuTrickle(t.string(1), t.int64(2) == 1 ? SfuTarget.subscriber : SfuTarget.publisher);
    }
    if (m.message(5) case final u?) return SfuUpdate([for (final p in u.messages(1)) SfuParticipant._from(p)]);
    if (m.message(6) case final p?) return SfuTrackPublished(p.string(1), p.message(2)?.string(1) ?? '');
    if (m.message(8) case final l?) return SfuLeave(canReconnect: l.boolean(1), reason: l.int64(2));
    if (m.has(16)) return SfuRefreshToken(m.string(16));
    return const SfuOther();
  }
}

/// `join`: this participant and the others already in the room.
final class SfuJoin extends SfuResponse {
  const SfuJoin(
      {required this.participant,
      required this.others,
      required this.subscriberPrimary,
      required this.pingTimeout,
      required this.pingInterval});
  final SfuParticipant participant;
  final List<SfuParticipant> others;
  final bool subscriberPrimary;

  /// Seconds; 0 when the SFU asks for no pings.
  final int pingTimeout;
  final int pingInterval;
}

/// The SFU's answer to the publisher's offer, or its offer for the subscriber connection.
final class SfuDescription extends SfuResponse {
  const SfuDescription(this.target, this.type, this.sdp, this.id);
  final SfuTarget target;
  final String type;
  final String sdp;
  final int id;
}

/// One of the SFU's ICE candidates (JSON of `RTCIceCandidateInit`) for one of its two connections.
final class SfuTrickle extends SfuResponse {
  const SfuTrickle(this.candidateInit, this.target);
  final String candidateInit;
  final SfuTarget target;
}

/// Participants joined, changed or left.
final class SfuUpdate extends SfuResponse {
  const SfuUpdate(this.participants);
  final List<SfuParticipant> participants;
}

/// A track this side added is accepted: its client ID and the SFU's track ID.
final class SfuTrackPublished extends SfuResponse {
  const SfuTrackPublished(this.cid, this.trackSid);
  final String cid;
  final String trackSid;
}

/// The SFU closes this participant's session.
final class SfuLeave extends SfuResponse {
  const SfuLeave({required this.canReconnect, required this.reason});
  final bool canReconnect;
  final int reason;
}

/// A renewed join token, for a reconnect.
final class SfuRefreshToken extends SfuResponse {
  const SfuRefreshToken(this.token);
  final String token;
}

/// Anything else (speakers, quality, stream states…): not used.
final class SfuOther extends SfuResponse {
  const SfuOther();
}

/// The `SignalRequest`s this client sends.
abstract final class SfuRequest {
  static Uint8List _wrap(int field, PbWriter inner) => (PbWriter()..message(field, inner)).toBytes();

  static PbWriter _description(String type, String sdp, int id) => PbWriter()
    ..string(1, type)
    ..string(2, sdp)
    ..int64(3, id);

  /// The publisher connection's offer.
  static Uint8List offer(String sdp, {int id = 0}) => _wrap(1, _description('offer', sdp, id));

  /// The answer to the SFU's offer for the subscriber connection ([id]: the offer's).
  static Uint8List answer(String sdp, {int id = 0}) => _wrap(2, _description('answer', sdp, id));

  /// One of this side's ICE candidates, as `RTCIceCandidateInit` JSON.
  static Uint8List trickle(String candidateInit, SfuTarget target) => _wrap(
      3,
      PbWriter()
        ..string(1, candidateInit)
        ..int64(2, target.index));

  /// Announces a track before the offer that carries it: [cid] is the local track's ID. Marked as end-to-end
  /// encrypted (`Encryption.Type` GCM), so the SFU never treats its frames as readable.
  static Uint8List addTrack({required String cid, required SfuTrackType type, int width = 0, int height = 0}) => _wrap(
      4,
      PbWriter()
        ..string(1, cid)
        ..string(2, type == SfuTrackType.video ? 'camera' : 'microphone')
        ..int64(3, type.index)
        ..int64(4, width)
        ..int64(5, height)
        ..int64(8, type == SfuTrackType.video ? 1 : 2)
        ..int64(14, 1));

  /// Mutes or unmutes a published track (the SFU's track ID).
  static Uint8List mute(String trackSid, {required bool muted}) => _wrap(
      5,
      PbWriter()
        ..string(1, trackSid)
        ..boolean(2, muted));

  /// This side leaves.
  static Uint8List leave() => _wrap(8, PbWriter());

  /// A keepalive (`ping_req`).
  static Uint8List ping(int timestampMs) => _wrap(16, PbWriter()..int64(1, timestampMs));
}

/// A WebSocket's two directions, so tests can stand in for the SFU.
abstract interface class SfuSocket {
  Stream<List<int>> get frames;
  void send(Uint8List bytes);
  Future<void> close();
}

final class _IoSocket implements SfuSocket {
  _IoSocket(this._ws);
  final WebSocket _ws;

  @override
  Stream<List<int>> get frames =>
      _ws.where((f) => f is List<int>).map((f) => f as List<int>);

  @override
  void send(Uint8List bytes) => _ws.add(bytes);

  @override
  Future<void> close() => _ws.close();
}

/// Opens the WebSocket to [url] (the SFU's `wss://…/rtc?…`).
typedef SfuConnector = Future<SfuSocket> Function(Uri url);

Future<SfuSocket> _ioConnect(Uri url) async => _IoSocket(await WebSocket.connect(url.toString()));

/// The URL a join opens: the SFU's base URL with `/rtc`, the token and the protocol version.
Uri sfuJoinUrl(String base, String token) {
  final b = Uri.parse(base.endsWith('/') ? base.substring(0, base.length - 1) : base);
  return b.replace(path: '${b.path}/rtc', queryParameters: {
    'access_token': token,
    'auto_subscribe': '1',
    'protocol': '$sfuProtocol',
    'sdk': 'antenna',
  });
}

/// One participant's signalling connection.
final class SfuSignal {
  SfuSignal._(this._socket, this._token);

  /// Connects with [token] and waits for the SFU's `join` (at most [timeout]).
  static Future<SfuSignal> connect(String base, String token,
      {SfuConnector connect = _ioConnect, Duration timeout = const Duration(seconds: 15)}) async {
    final socket = await connect(sfuJoinUrl(base, token)).timeout(timeout);
    final s = SfuSignal._(socket, token);
    s._sub = socket.frames.listen(s._on, onDone: s._done, onError: (Object _) => s._done());
    try {
      s.join = await s._joined.future.timeout(timeout);
    } on TimeoutException {
      await s.close();
      throw const XProtocolException('sfu: no join');
    }
    final every = s.join.pingInterval;
    if (every > 0) {
      s._ping = Timer.periodic(Duration(seconds: every), (_) => s._send(SfuRequest.ping(DateTime.now().millisecondsSinceEpoch)));
    }
    return s;
  }

  final SfuSocket _socket;
  StreamSubscription<List<int>>? _sub;
  Timer? _ping;
  final _joined = Completer<SfuJoin>();
  // Not a broadcast stream: LiveKit offers the subscriber connection, with its candidates, at once after the join,
  // before the engine has made its peer connections and listens; they wait here for it (one listener)
  final _out = StreamController<SfuResponse>();
  bool _closed = false;
  String _token;

  /// The `join` the SFU answered with.
  late final SfuJoin join;

  /// Everything after the join, in order, from the first message on whenever it is listened to (once).
  Stream<SfuResponse> get responses => _out.stream;

  /// The newest join token (the SFU renews it while the participant stays).
  String get token => _token;

  bool get closed => _closed;

  void _on(List<int> frame) {
    final SfuResponse r;
    try {
      r = SfuResponse.decode(frame);
    } on XProtocolException {
      return;
    }
    if (r is SfuJoin && !_joined.isCompleted) {
      _joined.complete(r);
      return;
    }
    if (r is SfuRefreshToken) _token = r.token;
    if (!_out.isClosed) _out.add(r);
  }

  void _done() {
    if (_closed) return;
    _closed = true;
    _ping?.cancel();
    if (!_out.isClosed) unawaited(_out.close());
  }

  void _send(Uint8List b) {
    if (!_closed) _socket.send(b);
  }

  void offer(String sdp) => _send(SfuRequest.offer(sdp));
  void answer(String sdp, int id) => _send(SfuRequest.answer(sdp, id: id));
  void trickle(String candidateInit, SfuTarget target) => _send(SfuRequest.trickle(candidateInit, target));
  void addTrack(String cid, SfuTrackType type, {int width = 0, int height = 0}) =>
      _send(SfuRequest.addTrack(cid: cid, type: type, width: width, height: height));
  void mute(String trackSid, {required bool muted}) => _send(SfuRequest.mute(trackSid, muted: muted));

  /// Leaves and closes.
  Future<void> close() async {
    if (!_closed) {
      try {
        _socket.send(SfuRequest.leave());
      } on Object {
        // already gone
      }
    }
    _done();
    await _sub?.cancel();
    await _socket.close();
  }
}

/// `RTCIceCandidateInit` as LiveKit's trickle carries it.
String sfuCandidateJson(String candidate, String? mid, int? index) =>
    json.encode({'candidate': candidate, 'sdpMid': mid, 'sdpMLineIndex': index});
