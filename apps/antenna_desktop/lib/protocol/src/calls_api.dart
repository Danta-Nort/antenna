// SPDX-License-Identifier: AGPL-3.0-only
// Calls and relays (x-control/7, CONTROL §35; experimental) on any [XDaemon]: typed calls over `call`, so the socket
// client, the phone's embedded core and the test daemons share one implementation. On a computer an own relay is added
// with the CLI (`antenna call-relay add`); the phone, which has no CLI, adds the one its build carries
// ([relayGrantAdd]).

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

T _as<T extends Reply>(Reply r) {
  if (r is T) return r;
  throw XProtocolException('expected ${T.toString()}, got ${r.runtimeType}');
}

extension CallCommands on XDaemon {
  Future<CallServersReply> callServers(String contact, {String? call}) async =>
      _as<CallServersReply>(await this.call(CallServersRequest(contact, call: call)));

  Future<CallInfo> callStart(String contact, {required bool video, required String sdp}) async =>
      _as<CallReply>(await call(CallStartRequest(contact: contact, video: video, sdp: sdp))).info;

  Future<CallInfo> callAnswer(String callId, String sdp) async =>
      _as<CallReply>(await call(CallAnswerRequest(call: callId, sdp: sdp))).info;

  Future<void> callIce(String callId, List<CallCandidate> candidates, {bool end = false}) async =>
      _as<DoneReply>(await call(CallIceRequest(call: callId, candidates: candidates, end: end)));

  Future<void> callRenegotiate(String callId, {required String kind, required String sdp}) async =>
      _as<DoneReply>(await call(CallRenegotiateRequest(call: callId, kind: kind, sdp: sdp)));

  Future<CallInfo> callHangup(String callId, String reason) async =>
      _as<CallReply>(await call(CallHangupRequest(call: callId, reason: reason))).info;

  Future<List<CallInfo>> calls() async => _as<CallsReply>(await call(const CallsRequest())).calls;

  Future<RelayGrantsReply> relayGrants() async => _as<RelayGrantsReply>(await call(const RelayGrantsRequest()));

  Future<RelayGrantsReply> relayGrantAdd(String id, List<String> urls, String secret) async =>
      _as<RelayGrantsReply>(await call(RelayGrantAddRequest(id: id, urls: urls, secret: secret)));

  Future<RelayGrantsReply> relayGrantShare(String id, String contact, {bool any = false}) async =>
      _as<RelayGrantsReply>(await call(RelayGrantShareRequest(id: id, contact: contact, any: any)));

  Future<RelayGrantsReply> relayGrantUnshare(String id, String contact) async =>
      _as<RelayGrantsReply>(await call(RelayGrantUnshareRequest(id: id, contact: contact)));
}
