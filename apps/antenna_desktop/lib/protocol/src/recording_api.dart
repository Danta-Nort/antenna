// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (x-control/9, CONTROL §43; experimental) on any [XDaemon].

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

T _as<T extends Reply>(Reply r) {
  if (r is T) return r;
  throw XProtocolException('expected ${T.toString()}, got ${r.runtimeType}');
}

extension RecordingCommands on XDaemon {
  Future<RecordingInfo> recordAsk(String callId, {required bool video}) async =>
      _as<RecordingReply>(await call(RecordAskRequest(call: callId, video: video))).info;

  Future<RecordingInfo> recordConsent(String callId, {required bool audio, bool? video, bool cannot = false}) async =>
      _as<RecordingReply>(
        await call(RecordConsentRequest(call: callId, audio: audio, video: video, cannot: cannot)),
      ).info;

  Future<RecordingInfo> recordStop(String callId) async =>
      _as<RecordingReply>(await call(RecordStopRequest(callId))).info;

  Future<RecordingInfo> recordDecide(String callId, {required bool send}) async =>
      _as<RecordingReply>(await call(RecordDecideRequest(call: callId, send: send))).info;

  Future<List<RecordingInfo>> recordDelete(String callId) async =>
      _as<RecordingsReply>(await call(RecordDeleteRequest(callId))).recordings;

  Future<void> recordScreen(String callId, {required bool captured}) async =>
      _as<DoneReply>(await call(RecordScreenRequest(call: callId, captured: captured)));

  Future<List<RecordingInfo>> recordings() async =>
      _as<RecordingsReply>(await call(const RecordingsRequest())).recordings;
}
