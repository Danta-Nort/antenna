// SPDX-License-Identifier: AGPL-3.0-only
// Calls and relays (x-control/7, CONTROL §35, PROTOCOL §26; experimental): the requests. A part of requests.dart. A
// daemon older than calls answers `unknown_command` (or `bad_request` from its strict parser): no call button then.

part of 'requests.dart';

/// The ICE servers for a call with [contact]; with [call] (an incoming one), the caller's relays where the level
/// allows. Reply: `call_servers`.
final class CallServersRequest extends XRequest {
  const CallServersRequest(this.contact, {this.call});
  final String contact;
  final String? call;
  @override
  String get cmd => 'call_servers';
  @override
  Json get fields => {'contact': contact, if (call != null) 'call': call};
}

/// Ring [contact] with the app's offer. Reply: `call`.
final class CallStartRequest extends XRequest {
  const CallStartRequest({required this.contact, required this.video, required this.sdp});
  final String contact;
  final bool video;
  final String sdp;
  @override
  String get cmd => 'call_start';
  @override
  Json get fields => {'contact': contact, 'media': video ? 'video' : 'audio', 'sdp': sdp};
}

/// Answer an incoming call. Reply: `call`.
final class CallAnswerRequest extends XRequest {
  const CallAnswerRequest({required this.call, required this.sdp});
  final String call;
  final String sdp;
  @override
  String get cmd => 'call_answer';
  @override
  Json get fields => {'call': call, 'sdp': sdp};
}

/// This side's ICE candidates (trickle); [end] after the last. Reply: `done`.
final class CallIceRequest extends XRequest {
  const CallIceRequest({required this.call, this.candidates = const [], this.end = false});
  final String call;
  final List<CallCandidate> candidates;
  final bool end;
  @override
  String get cmd => 'call_ice';
  @override
  Json get fields => {
    'call': call,
    'candidates': [for (final c in candidates) c.toJson()],
    if (end) 'end': true,
  };
}

/// A new offer or the answer to one during an answered call ([kind]: `offer` or `answer`). Reply: `done`.
final class CallRenegotiateRequest extends XRequest {
  const CallRenegotiateRequest({required this.call, required this.kind, required this.sdp});
  final String call;
  final String kind;
  final String sdp;
  @override
  String get cmd => 'call_renegotiate';
  @override
  Json get fields => {'call': call, 'kind': kind, 'sdp': sdp};
}

/// End, decline or cancel a call ([reason]: `ended`, `declined`, `busy`, `canceled`, `failed`). Reply: `call`.
final class CallHangupRequest extends XRequest {
  const CallHangupRequest({required this.call, required this.reason});
  final String call;
  final String reason;
  @override
  String get cmd => 'call_hangup';
  @override
  Json get fields => {'call': call, 'reason': reason};
}

/// The calls the daemon holds now. Reply: `calls`.
final class CallsRequest extends XRequest {
  const CallsRequest();
  @override
  String get cmd => 'calls';
  @override
  Json get fields => const {};
}

/// The relays, own and shared, without secrets. Reply: `relay_grants`.
final class RelayGrantsRequest extends XRequest {
  const RelayGrantsRequest();
  @override
  String get cmd => 'relay_grants';
  @override
  Json get fields => const {};
}

/// Add (or replace) the own relay [id]: its TURN [urls] and [secret] (lowercase hex, from `antenna-relay grant add`).
/// The phone's only way to hold a relay of its own (it has no CLI). The secret goes to the daemon and nowhere else
/// ([toString] never shows it). Reply: `relay_grants`.
final class RelayGrantAddRequest extends XRequest {
  const RelayGrantAddRequest({required this.id, required this.urls, required this.secret});
  final String id;
  final List<String> urls;
  final String secret;
  @override
  String get cmd => 'relay_grant_add';
  @override
  Json get fields => {'id': id, 'urls': urls, 'secret': secret};
}

/// Share the own relay [id] with [contact] (level 3 or above); [any]: every call of the contact may use it. Reply:
/// `relay_grants`.
final class RelayGrantShareRequest extends XRequest {
  const RelayGrantShareRequest({required this.id, required this.contact, this.any = false});
  final String id;
  final String contact;
  final bool any;
  @override
  String get cmd => 'relay_grant_share';
  @override
  Json get fields => {'id': id, 'contact': contact, 'scope': any ? 'any' : 'link'};
}

/// Stop sharing the own relay [id] with [contact]. Reply: `relay_grants`.
final class RelayGrantUnshareRequest extends XRequest {
  const RelayGrantUnshareRequest({required this.id, required this.contact});
  final String id;
  final String contact;
  @override
  String get cmd => 'relay_grant_unshare';
  @override
  Json get fields => {'id': id, 'contact': contact};
}
