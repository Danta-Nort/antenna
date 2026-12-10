// SPDX-License-Identifier: AGPL-3.0-only
// Calls and relays (x-control/7, CONTROL §35, PROTOCOL §26; experimental): the replies and events. A part of
// models.dart. The SDP and the candidates carry device addresses: the window hands them to WebRTC and never logs them.

part of 'models.dart';

/// An ICE server for WebRTC (`RTCIceServer`): TURN credentials minted for one call.
final class IceServer {
  const IceServer({required this.urls, required this.username, required this.credential, required this.expires});

  factory IceServer.fromJson(Json j) => IceServer(
    urls: _strList(j, 'urls'),
    username: _str(j, 'username'),
    credential: _str(j, 'credential'),
    expires: _optInt(j, 'expires') ?? 0,
  );

  final List<String> urls;
  final String username;
  final String credential;

  /// Unix seconds.
  final int expires;

  /// The map `RTCPeerConnection` takes.
  Json toWebRtc() => {'urls': urls, 'username': username, 'credential': credential};

  // The credential never reaches a log.
  @override
  String toString() => 'IceServer($urls, until $expires)';
}

/// `call_servers`: the ICE servers and the transport policy for one call.
final class CallServersReply extends Reply {
  const CallServersReply({required this.servers, required this.policy});

  factory CallServersReply.fromJson(Json j) => CallServersReply(
    servers: [for (final s in _list(j, 'servers')) IceServer.fromJson(s)],
    policy: _optStr(j, 'policy') ?? 'relay',
  );

  final List<IceServer> servers;

  /// `all` or `relay` (`iceTransportPolicy`); anything unknown is taken as `relay`, the safe one.
  final String policy;

  bool get relayOnly => policy != 'all';
}

/// One ICE candidate as WebRTC hands it over (`RTCIceCandidateInit`).
final class CallCandidate {
  const CallCandidate({required this.candidate, required this.mid, this.index});

  factory CallCandidate.fromJson(Json j) =>
      CallCandidate(candidate: _str(j, 'candidate'), mid: _str(j, 'mid'), index: _optInt(j, 'index'));

  final String candidate;
  final String mid;
  final int? index;

  Json toJson() => {'candidate': candidate, 'mid': mid, if (index != null) 'index': index};

  @override
  String toString() => 'CallCandidate(..)';
}

/// Where a call stands, as the daemon knows it (`phase`).
abstract final class CallPhase {
  static const calling = 'calling';
  static const ringing = 'ringing';
  static const incoming = 'incoming';
  static const answered = 'answered';
  static const ended = 'ended';
}

/// A call (`call` reply and event, an item of `calls`).
final class CallInfo {
  const CallInfo({
    required this.call,
    required this.contact,
    required this.linkId,
    required this.outgoing,
    required this.video,
    required this.phase,
    required this.relayOnly,
    required this.startedMs,
    this.answeredMs,
    this.offerSdp,
    this.reason,
    this.canRecord = false,
    this.contactCapturesScreen = false,
    this.sasEmoji = const [],
  });

  factory CallInfo.fromJson(Json j) => CallInfo(
    call: _str(j, 'call'),
    contact: _optStr(j, 'contact') ?? '',
    linkId: _optStr(j, 'link_id') ?? '',
    outgoing: _optStr(j, 'direction') == 'outgoing',
    video: _optStr(j, 'media') == 'video',
    phase: _optStr(j, 'phase') ?? CallPhase.ended,
    relayOnly: _bool(j, 'relay_only', fallback: true),
    startedMs: _optInt(j, 'started_ms') ?? 0,
    answeredMs: _optInt(j, 'answered_ms'),
    offerSdp: _optStr(j, 'offer_sdp'),
    reason: _optStr(j, 'reason'),
    canRecord: _bool(j, 'can_record'),
    contactCapturesScreen: _bool(j, 'contact_screen_captured'),
    sasEmoji: _strList(j, 'sas_emoji'),
  );

  /// 32 hex.
  final String call;
  final String contact;
  final String linkId;
  final bool outgoing;
  final bool video;

  /// [CallPhase].
  final String phase;

  /// The contact is at level 1–2 here: relays only, no ringing presence.
  final bool relayOnly;
  final int startedMs;
  final int? answeredMs;

  /// An incoming call's offer, while it rings.
  final String? offerSdp;

  /// How it ended: `ended`, `declined`, `busy`, `no_answer`, `canceled`, `failed`.
  final String? reason;

  /// The contact may be asked to record this call (x-control/9, CONTROL §43): its node takes `record/0` and it is at
  /// level 3 or above here. Without it the Record button is off.
  final bool canRecord;

  /// The contact's device says its screen is being captured (x-control/9, CONTROL §43).
  final bool contactCapturesScreen;

  /// The call's 4 emoji from both DTLS certificates (CONTROL §35, PROTOCOL §26.10, experimental), once answered: the
  /// same on both screens exactly when nobody is in the middle. Empty before the answer and from an older daemon.
  final List<String> sasEmoji;

  @override
  String toString() => 'CallInfo($phase, outgoing: $outgoing)';
}

/// `call` (`call_start`, `call_answer`, `call_hangup`).
final class CallReply extends Reply {
  const CallReply(this.info);
  final CallInfo info;
}

/// `calls`: the calls the daemon holds now.
final class CallsReply extends Reply {
  const CallsReply(this.calls);
  final List<CallInfo> calls;
}

/// A relay, without its secret (`relay_grants`).
final class RelayGrantInfo {
  const RelayGrantInfo({
    required this.id,
    required this.urls,
    required this.rev,
    this.from,
    this.scope,
    this.shared = const [],
  });

  factory RelayGrantInfo.fromJson(Json j) => RelayGrantInfo(
    id: _str(j, 'id'),
    from: _optStr(j, 'from'),
    urls: _strList(j, 'urls'),
    rev: _optInt(j, 'rev') ?? 0,
    scope: _optStr(j, 'scope'),
    shared: [for (final s in _list(j, 'shared')) RelayShared.fromJson(s)],
  );

  final String id;

  /// Received: the contact that shared it.
  final String? from;
  final List<String> urls;
  final int rev;

  /// Received: `link` or `any`.
  final String? scope;

  /// Own: the contacts it is shared with.
  final List<RelayShared> shared;
}

/// A contact an own relay is shared with.
final class RelayShared {
  const RelayShared({required this.contact, required this.linkId, required this.scope, required this.delivered});

  factory RelayShared.fromJson(Json j) => RelayShared(
    contact: _optStr(j, 'contact') ?? '',
    linkId: _optStr(j, 'link_id') ?? '',
    scope: _optStr(j, 'scope') ?? 'link',
    delivered: _bool(j, 'delivered'),
  );

  final String contact;
  final String linkId;
  final String scope;
  final bool delivered;
}

/// `relay_grants`.
final class RelayGrantsReply extends Reply {
  const RelayGrantsReply({required this.own, required this.received});

  factory RelayGrantsReply.fromJson(Json j) => RelayGrantsReply(
    own: [for (final g in _list(j, 'own')) RelayGrantInfo.fromJson(g)],
    received: [for (final g in _list(j, 'received')) RelayGrantInfo.fromJson(g)],
  );

  final List<RelayGrantInfo> own;
  final List<RelayGrantInfo> received;
}

/// A call changed (`call` event): it rings here (with the offer), the contact's device rings, it was answered, it
/// ended.
final class CallEvent extends XEvent {
  const CallEvent(this.info);
  final CallInfo info;
}

/// What the contact's side sent (`call_signal` event): exactly one of [answerSdp], [candidates], [renegotiateSdp].
final class CallSignalEvent extends XEvent {
  const CallSignalEvent({
    required this.call,
    required this.contact,
    this.answerSdp,
    this.candidates = const [],
    this.candidatesEnd = false,
    this.renegotiateKind,
    this.renegotiateSdp,
  });

  factory CallSignalEvent.fromJson(Json j) {
    final s = _obj(j, 'signal');
    final ice = _obj(s, 'ice');
    final re = _obj(s, 'renegotiate');
    return CallSignalEvent(
      call: _str(j, 'call'),
      contact: _optStr(j, 'contact') ?? '',
      answerSdp: _optStr(_obj(s, 'answer'), 'sdp'),
      candidates: [for (final c in _list(ice, 'candidates')) CallCandidate.fromJson(c)],
      candidatesEnd: _bool(ice, 'end'),
      renegotiateKind: _optStr(re, 'kind'),
      renegotiateSdp: _optStr(re, 'sdp'),
    );
  }

  final String call;
  final String contact;
  final String? answerSdp;
  final List<CallCandidate> candidates;
  final bool candidatesEnd;

  /// `offer` or `answer`.
  final String? renegotiateKind;
  final String? renegotiateSdp;
}
