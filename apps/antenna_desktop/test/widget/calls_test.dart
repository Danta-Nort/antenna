// SPDX-License-Identifier: AGPL-3.0-only
// 1:1 calls in the app (D-157, CONTROL §35) on the fake daemon with a fake WebRTC: the caller's offer goes with the
// daemon's relays and its candidates follow in one batch once the call has an id; the answer and the path's state move
// the screen; the callee answers with the call's own relays and takes candidates that came before the answer; a
// second call while one runs is answered busy; declining, hanging up and the daemon's end close the media; a contact
// that relays only and no relay set up never sends an offer; a refused microphone ends before anything leaves; the
// phone keeps its node open while a call runs; the build's relay is added once; a platform without WebRTC shows no
// call buttons and rings nothing.

import 'dart:async';

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/push_host.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/phone/android_calls.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/call_inband.dart';
import 'package:antenna_desktop/state/call_log.dart';
import 'package:antenna_desktop/state/call_quality.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/state/remote_video.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/calls/call_controls.dart';
import 'package:antenna_desktop/ui/calls/call_preview.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
const _callId = '0123456789abcdef0123456789abcdef';
const _offer = 'v=0 offer';
const _answer = 'v=0 answer';

class _CallsDaemon extends FakeDaemon {
  _CallsDaemon() : super(contacts: [emily]);

  final sent = <XRequest>[];
  CallServersReply servers = const CallServersReply(
      servers: [IceServer(urls: ['turns:relay.example.com:443?transport=tcp'], username: 'u', credential: 'c', expires: 1)],
      policy: 'all');
  List<RelayGrantInfo> own = [];
  List<CallInfo> current = [];

  /// `call_start` answers unknown_command this many times first (the contact's features not known yet).
  int unknownStarts = 0;

  /// `call_start` fails with this code (the contact could not be reached: `network`).
  String? startFails;

  /// `call_start` answers only once this completes (the offer still on its way to the contact).
  Completer<void>? startGate;

  CallInfo info(String phase,
          {bool outgoing = true, bool video = false, String? reason, String? offer, List<String> emoji = const []}) =>
      CallInfo(
        call: _callId,
        contact: emily.label,
        linkId: emily.linkId,
        outgoing: outgoing,
        video: video,
        phase: phase,
        relayOnly: false,
        startedMs: 1,
        reason: reason,
        offerSdp: offer,
        sasEmoji: emoji,
      );

  T last<T extends XRequest>() => sent.whereType<T>().last;

  @override
  Future<Reply> call(XRequest request) async {
    switch (request) {
      case CallServersRequest():
        sent.add(request);
        return servers;
      case CallStartRequest(:final video):
        sent.add(request);
        if (startGate != null) await startGate!.future;
        if (startFails != null) throw XControlException(startFails!, 'the contact could not be reached');
        if (unknownStarts > 0) {
          unknownStarts--;
          throw const XControlException(XErrorCode.unknownCommand, 'the contact does not take calls yet');
        }
        return CallReply(info(CallPhase.calling, video: video));
      case CallAnswerRequest():
        sent.add(request);
        return CallReply(info(CallPhase.answered, outgoing: false));
      case CallIceRequest() || CallHangupRequest() || CallRenegotiateRequest():
        sent.add(request);
        return const DoneReply(DaemonState.unknown);
      case CallsRequest():
        return CallsReply(current);
      case RelayGrantsRequest():
        return RelayGrantsReply(own: own, received: const []);
      case RelayGrantAddRequest(:final id, :final urls):
        sent.add(request);
        own = [RelayGrantInfo(id: id, urls: urls, rev: 1)];
        return RelayGrantsReply(own: own, received: const []);
      default:
        return super.call(request);
    }
  }
}

class _Peer implements CallPeer, CallPeerRestart, CallInBand, CallPeerVideo {
  final videoStarts = StreamController<void>.broadcast(sync: true);
  final videoLog = <String>[];
  @override
  Future<bool> addCamera() async {
    videoLog.add('add');
    return true;
  }

  @override
  Future<void> dropCamera() async => videoLog.add('drop');
  @override
  Future<String> renegotiateOffer() async {
    videoLog.add('offer');
    return 'v=0 video';
  }

  @override
  Future<void> rollback() async => videoLog.add('rollback');
  @override
  Stream<void> get remoteVideoStarts => videoStarts.stream;

  int restarts = 0;

  @override
  Future<String> restartOffer() async {
    restarts++;
    return 'v=0 restart $restarts';
  }

  final cands = StreamController<CallCandidate?>.broadcast(sync: true);
  final remote = StreamController<CallSideState>.broadcast(sync: true);
  final told = <CallSideState>[];
  final states = StreamController<CallPathState>.broadcast(sync: true);
  String? accepted;
  String? answeredOffer;
  final added = <CallCandidate>[];
  bool closed = false;
  bool muted = false;

  @override
  Stream<CallCandidate?> get candidates => cands.stream;
  @override
  Stream<CallPathState> get pathStates => states.stream;
  @override
  Future<String> offer() async {
    // Candidates start before the daemon has the offer (and so before the call has an id).
    cands.add(const CallCandidate(candidate: 'candidate:1 1 udp 1 203.0.113.5 5000 typ host', mid: '0', index: 0));
    return _offer;
  }

  @override
  Future<String> answer(String offerSdp) async {
    answeredOffer = offerSdp;
    return _answer;
  }

  @override
  Future<void> accept(String answerSdp) async => accepted = answerSdp;
  @override
  Future<void> addCandidate(CallCandidate c) async => added.add(c);
  @override
  Future<void> setMuted(bool m) async => muted = m;
  @override
  Future<void> setCamera(bool on) async {}
  @override
  Future<bool?> flipCamera() async {
    final f = flip;
    if (f != null) await f.future;
    return front = !front;
  }

  /// The camera switch finishes when this completes (`null`: at once).
  Completer<void>? flip;
  bool front = true;
  @override
  Future<void> setSpeaker(bool on) async {}
  @override
  Future<void> close() async => closed = true;
  @override
  Stream<CallSideState> get remoteStates => remote.stream;
  @override
  Future<void> sendState(CallSideState state) async => told.add(state);

  /// What the statistics say at their n-th reading (cumulative counters).
  CallStatsCounters Function(int n)? counters;
  int _read = 0;
  @override
  Future<CallStatsCounters?> statsCounters() async => counters?.call(++_read);
}

class _Engine implements CallEngine {
  final peers = <_Peer>[];
  bool deny = false;
  ({List<IceServer> servers, bool relayOnly, bool video})? opened;

  _Peer get peer => peers.last;

  @override
  Future<CallPeer> open({required List<IceServer> servers, required bool relayOnly, required bool video}) async {
    if (deny) throw CallMediaDenied(video);
    opened = (servers: servers, relayOnly: relayOnly, video: video);
    return (_Peer()..let(peers.add));
  }
}

extension<T> on T {
  T let(void Function(T) f) {
    f(this);
    return this;
  }
}

class _System implements CallSystem {
  final log = <String>[];

  /// What the screen was told, apart from [log].
  final screens = <String>[];
  bool answers = true;
  late void Function(String) userAnswers;
  late void Function(String) userEnds;
  late void Function(String, bool) userMutes;

  @override
  void listen({
    required void Function(String id) onAnswer,
    required void Function(String id) onEnd,
    required void Function(String id, bool muted) onMute,
    required void Function() onReset,
  }) {
    userAnswers = onAnswer;
    userEnds = onEnd;
    userMutes = onMute;
  }

  /// The system takes an incoming call (`false`: Do Not Disturb or its own limits refused it).
  bool rings = true;

  @override
  Future<bool> incoming(String id, String name, {required bool video}) async {
    log.add('incoming $name video=$video');
    return rings;
  }

  @override
  Future<void> outgoing(String id, String name, {required bool video}) async => log.add('outgoing $name');
  @override
  Future<void> connected(String id) async => log.add('connected');
  @override
  Future<bool> answer(String id) async {
    log.add('answer');
    return answers;
  }

  @override
  Future<void> end(String id) async => log.add('end');
  @override
  Future<void> ended(String id, String reason) async => log.add('ended $reason');
  @override
  Future<void> muted(String id, bool muted) async => log.add('muted $muted');
  @override
  Future<void> ringback(String id, {required bool on}) async => log.add('ringback $on');
  @override
  Future<void> screen({required bool keepOn, required bool proximity}) async =>
      screens.add('keepOn=$keepOn proximity=$proximity');
  @override
  Future<Map<String, String>> facts() async =>
      {'build': '263520000', 'os': 'iOS 26.1', 'device': 'iPhone17,2', 'network': 'cellular'};
}

Future<(AppModel, _CallsDaemon, _Engine)> _model({bool engine = true}) async {
  final d = _CallsDaemon();
  final e = _Engine();
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..callEngine = engine ? e : null
    ..callEndLinger = Duration.zero
    ..callReportLinger = Duration.zero;
  await m.connect();
  return (m, d, e);
}

Future<void> _flush() => Future<void>.delayed(const Duration(milliseconds: 120));

/// iOS's side on a phone launched in the background for a call (D-217): nothing parked, nothing released.
final class _Cold implements ParkHost {
  @override
  Future<int> park() async => 1;
  @override
  Future<int> resume() async => 0;
}

/// The Runner's push channel on an iPhone whose owner lets notifications show the name only: what it was asked to post.
final class _NoticePush implements PushHost, NotifyPreviewHost, NoticePostHost {
  final posted = <Map<String, Object?>>[];
  @override
  Future<void> register() async {}
  @override
  Stream<PushEvent> get events => const Stream.empty();
  @override
  Future<NotifyPreview?> preview() async => NotifyPreview.name;
  @override
  Future<void> setPreview(NotifyPreview p) async {}
  @override
  Future<void> post(Map<String, Object?> notice) async => posted.add(notice);
}

/// iOS's side on a phone whose guard released the core at a background task's expiry (T-32): the next resume opens it.
final class _Released implements ParkHost, ParkReleases {
  _Released(this.d);
  final _CallsDaemon d;
  bool released = true;

  /// At each resume, how many times the relays had been asked for.
  final serversAsked = <int>[];

  @override
  Future<bool> takeReleased() async {
    final r = released;
    released = false;
    return r;
  }

  @override
  Future<int> park() async => 1;

  @override
  Future<int> resume() async {
    serversAsked.add(d.sent.whereType<CallServersRequest>().length);
    return 0;
  }
}

class _Pip implements CallPip {
  final log = <String>[];
  late void Function(bool paused) cameraPaused;
  @override
  final ValueNotifier<bool> window = ValueNotifier(false);

  @override
  void listen({required void Function(bool paused) onCameraPaused}) => cameraPaused = onCameraPaused;
  @override
  Future<void> start(CallPeer peer) async => log.add('start');
  @override
  Future<void> stop() async => log.add('stop');
}

class _Sharer implements TextSharer {
  final shared = <String>[];
  bool available = true;
  @override
  Future<bool> share(String text) async {
    if (!available) return false;
    shared.add(text);
    return true;
  }
}

Future<(AppModel, _CallsDaemon, _Engine)> _screen(WidgetTester t) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  final (m, d, e) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 400));
  return (m, d, e);
}

void main() {
  test('a call out: the offer with the relays, candidates in one batch after it, the answer, connected, hang up',
      () async {
    final (m, d, e) = await _model();
    await m.startCall(emily.linkId, video: true);
    expect(d.last<CallServersRequest>().contact, emily.linkId);
    expect(e.opened!.video, isTrue);
    expect(e.opened!.relayOnly, isFalse);
    expect(e.opened!.servers.single.urls.single, startsWith('turns:'));
    final start = d.last<CallStartRequest>();
    expect((start.contact, start.video, start.sdp), (emily.linkId, true, _offer));
    expect(m.activeCall!.id, _callId);
    expect(m.activeCall!.stage, CallStage.calling);
    expect(m.parkHeld, isTrue, reason: 'the phone keeps its node open while a call runs');

    await _flush();
    final ice = d.sent.whereType<CallIceRequest>().toList();
    expect(ice, hasLength(1));
    expect((ice.single.call, ice.single.candidates.single.mid, ice.single.end), (_callId, '0', false));
    e.peer.cands.add(null); // gathering complete
    await _flush();
    expect(d.last<CallIceRequest>().end, isTrue);

    m.handleEvent(CallEvent(d.info(CallPhase.ringing)));
    expect(m.activeCall!.stage, CallStage.ringing);
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await _flush();
    expect(e.peer.accepted, _answer);
    expect(m.activeCall!.stage, CallStage.connecting);
    m.handleEvent(CallEvent(d.info(CallPhase.ringing))); // late: the screen does not go back
    expect(m.activeCall!.stage, CallStage.connecting);
    e.peer.states.add(CallPathState.connected);
    expect(m.activeCall!.stage, CallStage.connected);
    expect(m.activeCall!.connectedAt, isNotNull);

    await m.toggleMute();
    expect(e.peer.muted, isTrue);
    await m.hangUp();
    expect(d.last<CallHangupRequest>().reason, 'ended');
    expect(e.peer.closed, isTrue);
    await _flush();
    expect(m.activeCall, isNull);
    expect(m.parkHeld, isFalse);
  });

  test('a path that drops mid-call: reconnecting, an ICE restart over the signalling, connected again; ends only '
      'after the limit', () async {
    final (m, d, e) = await _model();
    m
      ..callRestartDelay = const Duration(milliseconds: 30)
      ..callRestartEvery = const Duration(milliseconds: 200)
      ..callRestartAfterAnswer = const Duration(milliseconds: 100)
      ..callReconnectLimit = const Duration(milliseconds: 600);
    final forwarded = <String>[];
    m.onCallEndedBadly = forwarded.add;
    await m.startCall(emily.linkId, video: true);
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await _flush();
    e.peer.states.add(CallPathState.connected);
    expect(m.activeCall!.stage, CallStage.connected);

    // The relay restarts: disconnected, then failed. The call stays, the caller offers an ICE restart.
    expect(d.mailboxFetches, 0);
    e.peer.states.add(CallPathState.disconnected);
    expect(m.activeCall!.stage, CallStage.reconnecting);
    e.peer.states.add(CallPathState.failed);
    await _flush();
    expect(m.activeCall!.over, isFalse, reason: 'a dropped path does not end the call');
    expect(d.mailboxFetches, 1,
        reason: 'the node reads its mailboxes again on fresh connections, once per drop: the restart travels there');
    final re = d.last<CallRenegotiateRequest>();
    expect((re.call, re.kind, re.sdp), (_callId, 'offer', 'v=0 restart 1'));
    // The new candidates go after the restart offer.
    e.peer.cands.add(const CallCandidate(candidate: 'candidate:3 1 udp 1 203.0.113.7 5002 typ relay', mid: '0'));
    await _flush();
    expect(d.sent.indexOf(re), lessThan(d.sent.indexOf(d.last<CallIceRequest>())));
    m.handleEvent(const CallSignalEvent(
        call: _callId, contact: 'Emily', renegotiateKind: 'answer', renegotiateSdp: 'v=0 restart answer'));
    await _flush();
    expect(e.peer.accepted, 'v=0 restart answer');
    e.peer.states.add(CallPathState.connected);
    expect(m.activeCall!.stage, CallStage.connected);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(m.activeCall!.over, isFalse, reason: 'the path came back: no end after the limit');
    expect(d.sent.whereType<CallHangupRequest>(), isEmpty);

    // Down again and never back. One restart at a time: the next goes only once the last was answered (an offer in
    // the contact's mailbox is late, not lost; the answer to an older offer would meet a newer one), shortly after
    // the answer when the path stays down. The call ends as failed after the limit.
    e.peer.states.add(CallPathState.failed);
    await _flush();
    expect(d.mailboxFetches, 2);
    expect(e.peer.restarts, 2);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(e.peer.restarts, 2, reason: 'no new offer while one waits for its answer');
    m.handleEvent(const CallSignalEvent(
        call: _callId, contact: 'Emily', renegotiateKind: 'answer', renegotiateSdp: 'v=0 restart answer 2'));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(e.peer.restarts, 3, reason: 'answered, and the path is still down: the next restart');
    expect(m.activeCall!.over, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(m.activeCall!.over, isTrue);
    expect(m.activeCall!.endReason, 'failed');
    expect(d.last<CallHangupRequest>().reason, 'failed');
    final report = (await m.callReportText())!;
    expect(report, contains('reconnect_gave_up'));
    expect(report, contains('ice restarts: '));
    await _flush();
    expect(forwarded, [report], reason: 'the same report goes to onCallEndedBadly, once');
  });

  // T-32: on a phone, the answer (maybe from the lock screen) first opens a core the iPhone released at a background
  // task's expiry while the call rang; only then does it ask for the relays and answer. Negative control (seen failing
  // once): `_acceptNow` without `callNeedsCore` asks `call_servers` of a released core, and no resume comes.
  test('an answer on a phone opens a released core again before it asks for anything', () async {
    final (m, d, _) = await _model();
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, video: false, offer: _offer)));
    final park = _Released(d);
    m.attachPark(park);
    await m.acceptCall();
    await _flush();
    expect(park.serversAsked, [0], reason: 'one resume, before the relays were asked for');
    expect(d.sent.whereType<CallServersRequest>(), isNotEmpty);
    expect(d.last<CallAnswerRequest>().call, _callId);
    m.disposePark();
  });

  // D-217: a call's VoIP push launched a closed app (iOS ended it, or it was swiped away): the node is locked, not
  // parked, and no owner session survived the process. The app holds a session for calls only: the call rings, is
  // answered from the lock screen and ends while the app's gate stays up, and the session ends with the call.
  // Negative control (seen failing once): `holdForCallPush` without `openCallSession` never heard the call.
  test('a call to a closed phone connects under a calls-only session while the app stays locked', () async {
    final d = _CallsDaemon()
      ..state = DaemonState.locked
      ..sessionToken = null;
    final e = _Engine();
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..callEngine = e
      ..callEndLinger = Duration.zero
      ..callReportLinger = Duration.zero;
    await m.connect();
    expect(m.phase, Phase.locked);
    m.attachPark(_Cold());
    await m.callPushed(_callId);
    expect(d.calls, contains('call_session'));
    expect(d.sessionToken, 'xos_call', reason: 'the calls-only token, as no owner session exists');
    final events = d.dialogs.whereType<FakeDialog>().lastWhere((x) => x.request is SubscribeRequest);
    // Only the call's events are taken from it (the core sends no others to this session either)
    events.emit(CallEvent(d.info(CallPhase.incoming, outgoing: false, video: false, offer: _offer)));
    await _flush();
    expect(m.activeCall?.stage, CallStage.incoming);
    await m.acceptCall();
    await _flush();
    expect(d.sent.whereType<CallServersRequest>(), isNotEmpty);
    expect(d.last<CallAnswerRequest>().call, _callId);
    expect(m.phase, Phase.locked, reason: "the app's gate stays up");
    events.emit(CallEvent(d.info(CallPhase.ended, outgoing: false, reason: 'hangup')));
    await _flush();
    final session = d.dialogs.whereType<FakeDialog>().lastWhere((x) => x.request is CallSessionRequest);
    expect(session.cancelled, isTrue, reason: 'the call is over: the core locks the node it opened');
    expect(events.cancelled, isTrue);
    expect(d.sessionToken, isNull);
    m.disposePark();
  });

  // D-164 as amended 2026-12-07: while the call's session holds the data folder, the Notification Service Extension
  // cannot run for a message that comes meanwhile. The session asks the core to tell what it reads, with the owner's
  // choice of what a notification shows, and the Runner posts each notice the core tells. Negative control (seen
  // failing once): with the listener taking call events only, nothing was posted.
  test('a calls-only session asks for notices with the owner\'s choice and the Runner posts them', () async {
    final d = _CallsDaemon()
      ..state = DaemonState.locked
      ..sessionToken = null;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..callEngine = _Engine()
      ..callEndLinger = Duration.zero
      ..callReportLinger = Duration.zero;
    await m.connect();
    final push = _NoticePush();
    m.attachPush(push);
    await _flush();
    m.attachPark(_Cold());
    await m.callPushed(_callId);
    final session = d.dialogs.whereType<FakeDialog>().lastWhere((x) => x.request is CallSessionRequest);
    expect((session.request as CallSessionRequest).preview, 'name');
    expect(session.request.fields, {'preview': 'name'});
    final events = d.dialogs.whereType<FakeDialog>().lastWhere((x) => x.request is SubscribeRequest);
    const notice = {'title': 'Emily', 'kind': 'text', 'text': null, 'thread': 'ab12', 'level': 'active'};
    events.emit(const NoticeEvent(notice));
    await _flush();
    expect(push.posted, [notice]);
    m.disposePark();
  });

  test('a computer never asks for a calls-only session', () async {
    final (m, d, _) = await _model();
    await m.callPushed(_callId);
    expect(d.calls, isNot(contains('call_session')));
  });

  test('the callee answers the caller\'s ICE restart and waits for it on its own failed path', () async {
    final (m, d, e) = await _model();
    m.callReconnectLimit = const Duration(milliseconds: 300);
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, video: true, offer: _offer)));
    await m.acceptCall();
    e.peer.states.add(CallPathState.connected);
    e.peer.states.add(CallPathState.failed);
    await _flush();
    expect(m.activeCall!.stage, CallStage.reconnecting);
    expect(e.peer.restarts, 0, reason: 'only the caller offers, so the two restarts never collide');
    expect(d.mailboxFetches, 1, reason: "the caller's restart comes through this node's mailbox");
    m.handleEvent(const CallSignalEvent(
        call: _callId, contact: 'Emily', renegotiateKind: 'offer', renegotiateSdp: 'v=0 restart 1'));
    await _flush();
    expect(e.peer.answeredOffer, 'v=0 restart 1');
    final re = d.last<CallRenegotiateRequest>();
    expect((re.kind, re.sdp), ('answer', _answer));
    e.peer.states.add(CallPathState.connected);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(m.activeCall!.stage, CallStage.connected);
  });

  test('no candidates leave before call_start returns, even when the call event brought the id earlier', () async {
    // On a real network a candidate step sent while the offer travels can overtake it; the contact's node drops a
    // step of a call it does not know yet, and the call then fails on the missing step (TROUBLESHOOTING).
    final (m, d, e) = await _model();
    d.startGate = Completer<void>();
    final started = m.startCall(emily.linkId, video: false);
    await _flush();
    m.handleEvent(CallEvent(d.info(CallPhase.calling)));
    expect(m.activeCall!.id, _callId);
    e.peer.cands.add(const CallCandidate(candidate: 'candidate:2 1 udp 1 203.0.113.6 5001 typ host', mid: '0'));
    await _flush();
    expect(d.sent.whereType<CallIceRequest>(), isEmpty, reason: 'the offer has not been taken yet');
    d.startGate!.complete();
    await started;
    await _flush();
    final ice = d.sent.whereType<CallIceRequest>().toList();
    expect(ice, hasLength(1));
    expect(ice.single.candidates, hasLength(2));
    expect(d.sent.indexWhere((r) => r is CallStartRequest), lessThan(d.sent.indexOf(ice.single)));
  });

  test('a call in: rings, answered with its own relays, the early candidates applied after the answer', () async {
    final (m, d, e) = await _model();
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, video: true, offer: _offer)));
    expect(m.activeCall!.stage, CallStage.incoming);
    expect(m.activeCall!.contact, emily.label);
    expect(d.sent, isEmpty, reason: 'nothing leaves before the owner answers');
    const early = CallCandidate(candidate: 'candidate:2 1 udp 1 203.0.113.9 6000 typ srflx', mid: '0');
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', candidates: [early]));

    await m.acceptCall();
    expect(d.last<CallServersRequest>().call, _callId);
    expect(e.peer.answeredOffer, _offer);
    expect(e.peer.added.single.candidate, early.candidate);
    final a = d.last<CallAnswerRequest>();
    expect((a.call, a.sdp), (_callId, _answer));
    expect(m.activeCall!.stage, CallStage.connecting);

    m.handleEvent(CallEvent(d.info(CallPhase.ended, outgoing: false, reason: 'ended')));
    await _flush();
    expect(e.peer.closed, isTrue);
    expect(m.activeCall, isNull);
  });

  test('a second call while one runs is answered busy; declining says declined', () async {
    final (m, d, _) = await _model();
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    const other = 'ffffffffffffffffffffffffffffffff';
    m.handleEvent(CallEvent(CallInfo(
        call: other,
        contact: 'Jordan',
        linkId: jordan.linkId,
        outgoing: false,
        video: false,
        phase: CallPhase.incoming,
        relayOnly: false,
        startedMs: 2,
        offerSdp: _offer)));
    await _flush();
    final busy = d.last<CallHangupRequest>();
    expect((busy.call, busy.reason), (other, 'busy'));
    expect(m.activeCall!.id, _callId);

    await m.declineCall();
    expect((d.last<CallHangupRequest>().call, d.last<CallHangupRequest>().reason), (_callId, 'declined'));
  });

  test('relay only with no relay: no offer leaves; a refused microphone: neither', () async {
    final (m, d, e) = await _model();
    d.servers = const CallServersReply(servers: [], policy: 'relay');
    await m.startCall(emily.linkId, video: false);
    expect(d.sent.whereType<CallStartRequest>(), isEmpty);
    expect(e.opened, isNull);
    expect(m.activeCall!.endReason, 'no_relay');
    await _flush();

    d.servers = const CallServersReply(
        servers: [IceServer(urls: ['turn:relay.example.com:3478?transport=udp'], username: 'u', credential: 'c', expires: 1)],
        policy: 'relay');
    e.deny = true;
    await m.startCall(emily.linkId, video: true);
    expect(d.sent.whereType<CallStartRequest>(), isEmpty);
    expect(m.activeCall!.endReason, 'media_denied');
    await _flush();

    e.deny = false;
    await m.startCall(emily.linkId, video: false);
    expect(e.opened!.relayOnly, isTrue, reason: 'the daemon said relay: WebRTC gathers relay candidates only');
  });

  test('the system call screen: it rings, the app\'s Accept goes through it, its End and Mute act here', () async {
    final (m, d, e) = await _model();
    final sys = _System();
    m.attachCallSystem(sys);
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, video: true, offer: _offer)));
    await _flush();
    expect(sys.log, ['incoming ${emily.label} video=true']);

    await m.acceptCall();
    expect(sys.log.last, 'answer');
    expect(d.sent.whereType<CallAnswerRequest>(), isEmpty, reason: 'the system answers first, then calls back');
    sys.userAnswers(_callId);
    await _flush();
    expect(d.sent.whereType<CallAnswerRequest>(), hasLength(1));

    sys.userMutes(_callId, true);
    await _flush();
    expect((m.activeCall!.muted, e.peer.muted), (true, true));
    expect(sys.log.where((l) => l.startsWith('muted')), isEmpty, reason: 'a mute from the system is not sent back');

    sys.userEnds(_callId);
    await _flush();
    expect(d.last<CallHangupRequest>().reason, 'ended');
    expect(e.peer.closed, isTrue);
    expect(sys.log.where((l) => l == 'end'), isEmpty, reason: 'the system ended it: the app does not ask again');

    // A system that cannot answer: the app answers itself. The contact ends: the system is told.
    sys.answers = false;
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    await m.acceptCall();
    expect(d.sent.whereType<CallAnswerRequest>(), hasLength(2));
    m.handleEvent(CallEvent(d.info(CallPhase.ended, outgoing: false, reason: 'ended')));
    await _flush();
    expect(sys.log.last, 'ended ended');

    // A call out: reported once it has an id, connected once the path is up; the app's End goes to the system.
    await m.startCall(emily.linkId, video: false);
    await _flush();
    expect(sys.log.skip(sys.log.length - 2), ['outgoing ${emily.label}', 'ringback true']);
    e.peer.states.add(CallPathState.connected);
    expect(sys.log.skip(sys.log.length - 2), ['connected', 'ringback false']);
    await m.hangUp();
    expect(sys.log, containsAllInOrder(['connected', 'end', 'ended ended']));
  });

  test('right after pairing the call is asked again until the contact\'s features arrive; then it is unsupported',
      () async {
    final (m, d, _) = await _model();
    d.unknownStarts = 2;
    await m.startCall(emily.linkId, video: false);
    expect(d.sent.whereType<CallStartRequest>(), hasLength(3));
    expect(m.activeCall!.stage, CallStage.calling);
    await m.hangUp();
    await _flush();

    m.callFeatureWait = Duration.zero;
    d.unknownStarts = 5;
    await m.startCall(emily.linkId, video: false);
    expect(m.activeCall!.endReason, 'unsupported');
  });

  test('the build relay is added once', () async {
    final (m, d, _) = await _model();
    m.builtInCallRelay = 'family|turns:relay.example.com:443?transport=tcp,turn:relay.example.com:3478|${'ab' * 16}';
    await m.refreshCalls();
    final add = d.last<RelayGrantAddRequest>();
    expect((add.id, add.urls.length, add.secret.length), ('family', 2, 32));
    expect(add.toString(), isNot(contains('abab')), reason: 'the secret never reaches a log');
    await m.refreshCalls();
    expect(d.sent.whereType<RelayGrantAddRequest>(), hasLength(1));
  });

  testWidgets('the call screen: an incoming call, Accept; no buttons and no ring without WebRTC', (t) async {
    t.view.physicalSize = const Size(1440, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final (m, d, e) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await t.pumpWidget(XApp(model: m));
    await t.pump(const Duration(milliseconds: 400));
    await t.runAsync(() => m.select(emily.linkId));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('chat-call-voice')), findsOneWidget);
    expect(find.byKey(const Key('chat-call-video')), findsOneWidget);

    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, video: true, offer: _offer)));
    await t.pump();
    expect(find.byKey(const Key('call-screen')), findsOneWidget);
    expect(find.text(en.callIncomingVideo), findsOneWidget);
    await t.tap(find.byKey(const Key('call-accept')));
    await t.runAsync(_flush);
    await t.pump();
    expect(d.sent.whereType<CallAnswerRequest>(), hasLength(1));
    expect(find.byKey(const Key('call-hangup')), findsOneWidget);
    expect(find.text(en.callConnecting), findsOneWidget);
    await t.tap(find.byKey(const Key('call-hangup')));
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('call-screen')), findsNothing);

    m.callEngine = null;
    await t.pumpWidget(XApp(model: m, key: const Key('again')));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('chat-call-voice')), findsNothing);
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    await t.pump();
    expect(find.byKey(const Key('call-screen')), findsNothing);
    expect(e.peers, hasLength(1));
  });

  // The phone pushes a chat as a route over the home screen: the call screen must cover every route, or a call
  // started from a chat runs hidden under it with no way to hang up (the live call test on the simulator found it).
  testWidgets('the call screen covers a pushed route (a chat on the phone)', (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final (m, d, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(XApp(model: m, navigatorKey: nav));
    await t.pump(const Duration(milliseconds: 400));
    unawaited(nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: Text('a chat', key: Key('pushed-chat')))))));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('pushed-chat')), findsOneWidget);

    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    await t.pump();
    expect(find.byKey(const Key('call-accept')).hitTestable(), findsOneWidget);
    await t.tap(find.byKey(const Key('call-accept')));
    await t.runAsync(_flush);
    await t.pump();
    expect(find.byKey(const Key('call-hangup')).hitTestable(), findsOneWidget);
    await t.tap(find.byKey(const Key('call-hangup')));
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('call-screen')), findsNothing);
    expect(find.byKey(const Key('pushed-chat')), findsOneWidget, reason: 'the chat is still there after the call');
  });

  test('the ringback: on once the offer reached the contact, through Ringing, off at the answer and at the end',
      () async {
    final (m, d, e) = await _model();
    final sys = _System();
    m.attachCallSystem(sys);
    await m.startCall(emily.linkId, video: false);
    await _flush();
    expect(sys.log, ['outgoing ${emily.label}', 'ringback true'], reason: 'after CallKit has the call, in its session');
    expect(m.activeCall!.offerReached, isTrue);
    m.handleEvent(CallEvent(d.info(CallPhase.ringing)));
    await _flush();
    expect(sys.log.where((l) => l.startsWith('ringback')), ['ringback true'], reason: 'Ringing keeps the same tone');
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await _flush();
    expect(sys.log.last, 'ringback false');
    e.peer.states.add(CallPathState.connected);
    await m.hangUp();
    await _flush();
    expect(sys.log.where((l) => l.startsWith('ringback')), ['ringback true', 'ringback false']);

    // A contact without presence never says it rings: the tone plays in Calling…, and stops when the caller gives up.
    await m.startCall(emily.linkId, video: false);
    await _flush();
    expect(m.activeCall!.stage, CallStage.calling);
    expect(sys.log.last, 'ringback true');
    await m.hangUp();
    await _flush();
    expect(sys.log, containsAllInOrder(['ringback true', 'ringback false', 'end']));

    // The offer never reached the contact: no ringback at all, and the report knows why.
    final before = sys.log.length;
    d.startFails = 'network';
    await m.startCall(emily.linkId, video: false);
    await _flush();
    expect(sys.log.skip(before).where((l) => l.startsWith('ringback')), isEmpty);
    expect((m.activeCall!.endReason, m.activeCall!.trace.offerReached, m.activeCall!.trace.startError),
        ('error', false, 'network'));
  });

  testWidgets('the caller sees Calling…, Ringing…, Connecting… and then the time', (t) async {
    final (m, d, e) = await _screen(t);
    await t.runAsync(() => m.startCall(emily.linkId, video: false));
    await t.pump();
    expect(find.text(en.callCalling), findsOneWidget);
    m.handleEvent(CallEvent(d.info(CallPhase.ringing)));
    await t.pump();
    expect(find.text(en.callRinging), findsOneWidget);
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    await t.pump();
    expect(find.text(en.callConnecting), findsOneWidget);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(find.text('00:00'), findsOneWidget);
    expect(find.byKey(const Key('call-report')), findsNothing);
    await t.tap(find.byKey(const Key('call-hangup')));
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('call-screen')), findsNothing, reason: 'an ordinary end does not wait for Close');
  });

  testWidgets('a call that could not connect: the screen stays with Send call report, which shares no name', (t) async {
    final sharer = _Sharer();
    TextSharer.instance = sharer;
    addTearDown(() => TextSharer.instance = null);
    final (m, d, e) = await _screen(t);
    await t.runAsync(() async {
      await m.startCall(emily.linkId, video: false);
      e.peer.states.add(CallPathState.connecting);
      e.peer.states.add(CallPathState.failed);
      await _flush();
    });
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text(en.callEndFailed), findsOneWidget);
    expect(find.byKey(const Key('call-report')), findsOneWidget);
    expect(find.text(en.callReportHint), findsOneWidget);

    await t.tap(find.byKey(const Key('call-report')));
    await t.runAsync(_flush);
    await t.pump();
    final text = sharer.shared.single;
    expect(text, startsWith(en.callReportTitle));
    expect(text, contains('ended: failed (by path)'));
    expect(text, contains('offer reached the contact: yes'));
    expect(text, contains('candidates sent: host/udp 1'));
    expect(text, isNot(contains(emily.label)));
    expect(text, isNot(contains('203.0.113')));
    expect(text, isNot(contains('relay.example.com')));

    // No share sheet (a computer): the report is copied, and the button says so.
    sharer.available = false;
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.tap(find.byKey(const Key('call-report')));
    await t.runAsync(_flush);
    await t.pump();
    expect(copied, startsWith(en.callReportTitle));
    expect(find.text(en.callReportCopied), findsOneWidget);

    await t.tap(find.byKey(const Key('call-close')));
    await t.pump();
    expect(find.byKey(const Key('call-screen')), findsNothing);
  });

  testWidgets('a call that connected and ended normally: a small Call report button while its screen lingers; '
      'nothing goes to onCallEndedBadly', (t) async {
    final sharer = _Sharer();
    TextSharer.instance = sharer;
    addTearDown(() => TextSharer.instance = null);
    final (m, d, e) = await _screen(t);
    final forwarded = <String>[];
    m
      ..callEndLinger = const Duration(seconds: 1)
      ..callReportLinger = const Duration(seconds: 3)
      ..onCallEndedBadly = forwarded.add;
    await t.runAsync(() async {
      await m.startCall(emily.linkId, video: true);
      m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
      await _flush();
      e.peer.states.add(CallPathState.connected);
      await m.hangUp();
      await _flush();
    });
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('call-report')), findsNothing, reason: 'not a failure: no Send call report');
    expect(find.text(en.callReportShow), findsOneWidget);
    await t.tap(find.byKey(const Key('call-quality-report')));
    await t.runAsync(_flush);
    await t.pump();
    final text = sharer.shared.single;
    expect(text, startsWith(en.callReportTitle));
    expect(text, contains('ended: ended (by person)'));
    expect(text, contains('path_connected'));
    expect(text, isNot(contains(emily.label)));
    expect(find.byKey(const Key('call-screen')), findsNothing, reason: 'shared: the screen closes');
    expect(forwarded, isEmpty);
  });

  testWidgets('a declined call and a missed one offer no report', (t) async {
    final (m, d, _) = await _screen(t);
    await t.runAsync(() => m.startCall(emily.linkId, video: false));
    m.handleEvent(CallEvent(d.info(CallPhase.ended, reason: 'declined')));
    await t.runAsync(_flush);
    await t.pump();
    expect(find.byKey(const Key('call-report')), findsNothing);
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    m.handleEvent(CallEvent(d.info(CallPhase.ended, outgoing: false, reason: 'no_answer')));
    await t.runAsync(_flush);
    await t.pump();
    expect(find.byKey(const Key('call-report')), findsNothing, reason: 'a missed call is not a failure');
    await t.pump(const Duration(milliseconds: 10));
  });

  test('the screen: at the ear in a voice call, kept on on the speaker and in a video call, released at the end',
      () async {
    final (m, d, e) = await _model();
    final sys = _System();
    m.attachCallSystem(sys);
    await m.startCall(emily.linkId, video: false);
    expect(sys.screens, ['keepOn=false proximity=true']);
    await m.toggleSpeaker();
    await m.toggleSpeaker();
    await m.hangUp();
    expect(sys.screens, [
      'keepOn=false proximity=true',
      'keepOn=true proximity=false',
      'keepOn=false proximity=true',
      'keepOn=false proximity=false',
    ]);
    sys.screens.clear();
    await _flush();
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, video: true, offer: _offer)));
    expect(sys.screens, isEmpty, reason: 'nothing while it only rings');
    await m.acceptCall();
    sys.userAnswers(_callId); // the system answers
    await _flush();
    expect(sys.screens, ['keepOn=true proximity=false']);
  });

  testWidgets('a video call: one glass bar of controls at the bottom, always there; a tap on the picture hides it, '
      'any tap brings it back, and it never goes on its own; a voice call keeps it', (t) async {
    final (m, d, e) = await _screen(t);
    double shown() => t.widget<AnimatedOpacity>(find.byKey(const Key('call-controls'))).opacity;
    await t.runAsync(() => m.startCall(emily.linkId, video: true));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(shown(), 1);
    expect(find.byKey(const Key('call-glass')), findsOneWidget);
    final row = t.getRect(find.byKey(const Key('call-hangup')));
    expect(t.getRect(find.byKey(const Key('call-mute'))).center.dy, row.center.dy, reason: 'one row');
    expect(row.bottom, greaterThan(790), reason: 'at the very bottom');
    expect(row.height, lessThanOrEqualTo(48), reason: 'compact');
    await t.pump(const Duration(minutes: 1));
    expect(shown(), 1, reason: 'never hidden on its own');
    await t.tapAt(const Offset(195, 400));
    await t.pump();
    expect(shown(), 0);
    expect(find.byKey(const Key('call-hangup')).hitTestable(), findsNothing);
    await t.tapAt(const Offset(195, 780)); // anywhere, even where the bar was
    await t.pump();
    expect(shown(), 1);
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));

    await t.runAsync(() => m.startCall(emily.linkId, video: false));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    await t.tapAt(const Offset(195, 400));
    await t.pump();
    expect(shown(), 1, reason: 'a voice call keeps its controls');
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
  });

  testWidgets('the own picture can be dragged and settles in the nearest corner', (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(const Directionality(
        textDirection: TextDirection.ltr,
        child: CallPreview(top: 70, bottom: 100, child: ColoredBox(color: Colors.blue))));
    Rect at() => t.getRect(find.byKey(const Key('call-preview')));
    expect(at(), const Rect.fromLTWH(390 - 100 - 12, 70, 100, 150), reason: 'top right to begin with');
    await t.drag(find.byKey(const Key('call-preview')), const Offset(-250, 500));
    await t.pumpAndSettle();
    expect(at(), const Rect.fromLTWH(12, 844 - 150 - 100, 100, 150), reason: 'bottom left');
    await t.drag(find.byKey(const Key('call-preview')), const Offset(30, -100));
    await t.pumpAndSettle();
    expect(at().topLeft, const Offset(12, 844 - 150 - 100), reason: 'a small move goes back to its corner');
  });

  testWidgets('a tap on the small picture swaps the two; a drag does not; mirrored only for the own front camera',
      (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    var swaps = 0;
    var mine = true;
    await t.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: StatefulBuilder(
          builder: (context, setState) => CallPreview(
              onTap: () => setState(() {
                    swaps++;
                    mine = !mine;
                  }),
              child: Text(mine ? 'mine' : 'theirs')),
        )));
    await t.tap(find.byKey(const Key('call-preview')));
    await t.pump();
    expect((swaps, find.text('theirs').evaluate().length), (1, 1));
    await t.drag(find.byKey(const Key('call-preview')), const Offset(-250, 500));
    await t.pumpAndSettle();
    expect(swaps, 1, reason: 'a drag moves the tile, it does not swap');
    await t.tap(find.byKey(const Key('call-preview')));
    await t.pump();
    expect((swaps, find.text('mine').evaluate().length), (2, 1), reason: 'a tap on the tile swaps back');
    expect(callMirror(mine: true, front: true), isTrue);
    expect(callMirror(mine: true, front: false), isFalse, reason: 'the back camera is never mirrored');
    expect(callMirror(mine: false, front: true), isFalse, reason: 'the contact is never mirrored');
  });

  testWidgets('the speaker: filled when on; turned off, "Hold the phone to your ear" for a few seconds', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final (m, d, e) = await _screen(t);
    final sys = _System();
    m.attachCallSystem(sys);
    await t.runAsync(() => m.startCall(emily.linkId, video: true));
    await t.pump();
    bool filled() => t.widget<CallButton>(find.byKey(const Key('call-speaker'))).selected;
    expect(filled(), isTrue, reason: 'a video call starts on the speaker');
    await t.tap(find.byKey(const Key('call-speaker')));
    await t.runAsync(_flush);
    await t.pump();
    expect(filled(), isFalse);
    expect(find.text(en.callEarHint), findsOneWidget);
    await t.pump(const Duration(seconds: 5));
    expect(find.text(en.callEarHint), findsNothing);
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('the contact mutes or turns the camera off: said inside the call, shown on their picture, gone after; '
      'this side tells its own', (t) async {
    final (m, d, e) = await _screen(t);
    await t.runAsync(() => m.startCall(emily.linkId, video: true));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(e.peer.told, [const CallSideState()], reason: 'told once connected');
    expect(find.byKey(const Key('call-remote-mic-off')), findsNothing, reason: 'nothing said: no indicator');
    e.peer.remote.add(const CallSideState(mic: false));
    await t.pump();
    expect(find.text(en.callRemoteMicOff(m.activeCall!.contact)), findsOneWidget);
    expect(find.byKey(const Key('call-remote-mic-badge')), findsOneWidget);
    e.peer.remote.add(const CallSideState(mic: false, camera: false));
    await t.pump();
    expect(find.text(en.callRemoteCameraOff(m.activeCall!.contact)), findsOneWidget);
    expect(find.byType(XAvatar), findsWidgets, reason: 'their picture instead of a black video');
    e.peer.remote.add(const CallSideState());
    await t.pump();
    expect(find.byKey(const Key('call-remote-mic-off')), findsNothing);
    expect(find.byKey(const Key('call-remote-camera-off')), findsNothing);
    expect(find.byKey(const Key('call-remote-mic-badge')), findsNothing);

    await t.tap(find.byKey(const Key('call-mute')));
    await t.runAsync(_flush);
    await t.tap(find.byKey(const Key('call-camera')));
    await t.runAsync(_flush);
    expect(e.peer.told.skip(1), [const CallSideState(mic: false), const CallSideState(mic: false, camera: false)]);
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
  });

  test('a contact\'s state message is parsed strictly', () {
    expect(CallSideState.parse('{"mic":false,"cam":true,"q":3}'), const CallSideState(mic: false, quality: 3));
    expect(CallSideState.parse('{"mic":true,"later":"field"}'), const CallSideState());
    for (final bad in ['', 'x', '[]', '{"mic":"no"}', '{"q":5}', '{"q":0}', '{"q":2.5}', '{"paused":1}', '{"mic":false,"pad":"${'a' * 300}"}']) {
      expect(CallSideState.parse(bad), isNull, reason: bad);
    }
    expect(CallSideState.parse(const CallSideState(mic: false, quality: 2, paused: true).encode()),
        const CallSideState(mic: false, quality: 2, paused: true));
  });

  test('the bars: audio decides, a poor picture lowers to the middle at most, nothing arriving is the worst', () {
    expect(callQualityBars(audioReceived: 100, audioLost: 0, rttMs: 60, jitterMs: 10), 4);
    expect(callQualityBars(audioReceived: 98, audioLost: 2, rttMs: 60, jitterMs: 10), 3);
    expect(callQualityBars(audioReceived: 95, audioLost: 5), 2);
    expect(callQualityBars(audioReceived: 80, audioLost: 20), 1);
    expect(callQualityBars(audioReceived: 100, audioLost: 0, rttMs: 700), 1);
    expect(callQualityBars(audioReceived: 100, audioLost: 0, jitterMs: 80), 2);
    expect(callQualityBars(audioReceived: 0, audioLost: 0), 1);
    const good = (audioReceived: 100, audioLost: 0);
    expect(
        callQualityBars(
            audioReceived: good.audioReceived,
            audioLost: good.audioLost,
            expectVideo: true,
            videoReceived: 500,
            frameHeight: 720,
            fps: 30),
        4);
    expect(callQualityBars(audioReceived: good.audioReceived, audioLost: good.audioLost, expectVideo: true), 2,
        reason: 'no picture with the sound fine: the middle, not red');
    final meter = CallQualityMeter();
    expect(meter.add(const CallStatsCounters(audioReceived: 100), expectVideo: false), 4);
    expect(meter.add(const CallStatsCounters(audioReceived: 100), expectVideo: false), 1, reason: 'nothing new arrived');
    expect(meter.add(const CallStatsCounters(audioReceived: 180, audioLost: 20), expectVideo: false), 1);
  });

  testWidgets('both sides\' bars under the time; this side\'s bad connection says so; the bars go to the contact',
      (t) async {
    final (m, d, e) = await _screen(t);
    m.callQualityEvery = const Duration(milliseconds: 30);
    await t.runAsync(() => m.startCall(emily.linkId, video: true));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.counters = (n) =>
        CallStatsCounters(audioReceived: 100 * n, videoReceived: 400 * n, videoFrameHeight: 720, videoFps: 30);
    e.peer.states.add(CallPathState.connected);
    await t.runAsync(_flush);
    await t.pump();
    expect(m.activeCall!.bars, 4);
    expect(e.peer.told.last.quality, 4);
    expect(find.byKey(const Key('call-bars-me')), findsOneWidget);
    expect(find.byKey(const Key('call-bars-contact')), findsNothing, reason: 'the contact said nothing yet');
    e.peer.remote.add(const CallSideState(quality: 2));
    await t.pump();
    expect(find.byKey(const Key('call-bars-contact')), findsOneWidget);
    expect(find.text(en.callWeakVideo), findsNothing);
    e.peer.counters = (n) => CallStatsCounters(audioReceived: 100 * n, audioLost: 30 * n, videoReceived: 400 * n);
    await t.runAsync(_flush);
    await t.pump();
    expect(m.activeCall!.bars, 1);
    expect(find.text(en.callWeakVideo), findsOneWidget);
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
  });

  testWidgets('the call\'s 4 emoji from the daemon at the top; a tap explains them; none from an older daemon',
      (t) async {
    final (m, d, e) = await _screen(t);
    await t.runAsync(() => m.startCall(emily.linkId, video: false));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(find.byKey(const Key('call-emoji')), findsNothing, reason: 'no emoji from the daemon: none shown');
    m.handleEvent(CallEvent(d.info(CallPhase.answered, emoji: ['🐶', '🦁', '🐼', '🐓'])));
    await t.pump();
    expect(find.text('🐶 🦁 🐼 🐓'), findsOneWidget);
    expect(find.text(en.callEmojiHint), findsNothing);
    await t.tap(find.byKey(const Key('call-emoji')));
    await t.pump();
    expect(find.text(en.callEmojiHint), findsOneWidget);
    m.handleEvent(CallEvent(d.info(CallPhase.answered, emoji: ['🐶', '🦁'])));
    await t.pump();
    expect(find.text('🐶 🦁 🐼 🐓'), findsOneWidget, reason: 'anything but 4 is ignored');
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
  });

  test('flipping the camera: covered while it switches, mirrored only once the front camera really runs', () async {
    final (m, d, e) = await _model();
    await m.startCall(emily.linkId, video: true);
    e.peer.states.add(CallPathState.connected);
    final c = m.activeCall!;
    e.peer.flip = Completer<void>();
    final done = m.flipCamera();
    await Future<void>.delayed(Duration.zero);
    expect((c.flipping, c.frontCamera), (true, true), reason: 'the old camera keeps its mirroring until the switch ends');
    await m.flipCamera(); // a second tap meanwhile does nothing
    e.peer.flip!.complete();
    await done;
    expect((c.flipping, c.frontCamera), (false, false));
    e.peer.flip = null;
    await m.flipCamera();
    expect(c.frontCamera, isTrue);
    await m.hangUp();
  });

  testWidgets('picture in picture: ready once a video call connects, gone at the end; a camera paused in the '
      'background is told to the contact, whose screen shows "paused" and their picture', (t) async {
    final (m, d, e) = await _screen(t);
    final pip = _Pip();
    m.attachCallPip(pip);
    await t.runAsync(() => m.startCall(emily.linkId, video: true));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(pip.log, ['start']);
    pip.cameraPaused(true);
    expect(e.peer.told.last.paused, isTrue);
    pip.cameraPaused(false);
    expect(e.peer.told.last.paused, isFalse);
    e.peer.remote.add(const CallSideState(paused: true));
    await t.pump();
    expect(find.text(en.callRemotePaused(m.activeCall!.contact)), findsOneWidget);
    expect(find.byKey(const Key('call-remote-camera-off')), findsNothing);
    expect(find.byType(XAvatar), findsWidgets, reason: 'their picture instead of a frozen frame');
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(pip.log, ['start', 'stop']);

    await t.runAsync(() => m.startCall(emily.linkId, video: false));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(pip.log, ['start', 'stop'], reason: 'a voice call has no picture in picture (CallKit\'s pill returns to it)');
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
  });

  testWidgets('picture in picture on Android: in the small window the call screen is the contact alone, no controls; '
      'whole again once back', (t) async {
    final (m, d, e) = await _screen(t);
    final pip = _Pip();
    m.attachCallPip(pip);
    await t.runAsync(() => m.startCall(emily.linkId, video: true));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(find.byKey(const Key('call-controls')), findsOneWidget);
    expect(find.byKey(const Key('call-pip-window')), findsNothing);
    pip.window.value = true;
    await t.pump();
    expect(find.byKey(const Key('call-pip-window')), findsOneWidget);
    expect(find.byKey(const Key('call-controls')), findsNothing, reason: 'the window cannot take buttons');
    expect(find.byKey(const Key('call-hangup')), findsNothing);
    expect(find.descendant(of: find.byKey(const Key('call-pip-window')), matching: find.byType(XAvatar)), findsOneWidget,
        reason: 'their photo while their picture is not there');
    pip.window.value = false;
    await t.pump();
    expect(find.byKey(const Key('call-pip-window')), findsNothing);
    expect(find.byKey(const Key('call-controls')), findsOneWidget);
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
  });

  testWidgets('picture in picture: a voice call gets it once it becomes video (the contact\'s picture arrives)',
      (t) async {
    final (m, d, e) = await _screen(t);
    final pip = _Pip();
    m.attachCallPip(pip);
    await t.runAsync(() => m.startCall(emily.linkId, video: false));
    m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
    await t.runAsync(_flush);
    e.peer.states.add(CallPathState.connected);
    await t.pump();
    expect(pip.log, isEmpty, reason: 'a voice call has none');
    e.peer.videoStarts.add(null);
    await t.pump();
    expect(m.activeCall!.video, isTrue);
    expect(pip.log, ['start'], reason: 'the contact\'s picture arrived: the call is video now');
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(pip.log, ['start', 'stop']);
  });

  testWidgets('every call is a line in the chat: duration, missed, no answer, canceled, declined; a tap calls back',
      (t) async {
    t.view.physicalSize = const Size(1440, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final (m, d, e) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    final at = fixedNow.millisecondsSinceEpoch;
    CallLogEntry call(String id, {bool outgoing = true, bool video = false, bool answered = false, String? reason,
            int? ms}) =>
        CallLogEntry(
            id: id,
            linkId: emily.linkId,
            outgoing: outgoing,
            video: video,
            atMs: at - 3600000,
            answered: answered,
            reason: reason,
            durationMs: ms);
    m
      ..recordCall(call('a', answered: true, reason: 'ended', ms: 12 * 60000 + 5000))
      ..recordCall(call('b', video: true, answered: true, reason: 'ended', ms: 45000))
      ..recordCall(call('c', outgoing: false, video: true, reason: 'canceled'))
      ..recordCall(call('d', reason: 'no_answer'))
      ..recordCall(call('e', reason: 'canceled'))
      ..recordCall(call('f', outgoing: false, reason: 'declined'))
      ..recordCall(CallLogEntry(
          id: 'other', linkId: 'ffff', outgoing: true, video: false, atMs: at, answered: false, reason: 'no_answer'));
    await t.pumpWidget(XApp(model: m));
    await t.pump(const Duration(milliseconds: 400));
    await t.runAsync(() => m.select(emily.linkId));
    await t.pump(const Duration(milliseconds: 400));
    for (final text in [
      en.callLineVoice(en.callDurationMin(12)),
      en.callLineVideo(en.callDurationSec(45)),
      en.callLineMissedVideo,
      en.callEndNoAnswer,
      en.callLineCanceled,
      en.callLineDeclined,
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(find.byKey(const Key('call-line-other')), findsNothing, reason: 'another contact\'s call');
    await t.tap(find.byKey(const Key('call-line-b')));
    await t.runAsync(_flush);
    await t.pump();
    expect(m.activeCall?.video, isTrue, reason: 'a tap calls back with the same kind');
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(m.callsWith(emily.linkId).first.durationMs, isNotNull, reason: 'the oldest entry keeps its duration');
    final last = m.callsWith(emily.linkId).last;
    expect((last.outgoing, last.reason, last.answered), (true, 'canceled', false), reason: 'the call just made');
  });

  testWidgets('voice to video in one tap: the camera joins over a renegotiation; no answer keeps voice with a note; '
      'the other side switches to video when the picture arrives', (t) async {
    final (m, d, e) = await _screen(t);
    Future<void> connect({required bool outgoing}) async {
      if (outgoing) {
        await t.runAsync(() => m.startCall(emily.linkId, video: false));
        m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
      } else {
        m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
        await t.runAsync(m.acceptCall);
      }
      await t.runAsync(_flush);
      e.peer.states.add(CallPathState.connected);
      await t.pump();
    }

    Future<void> end() async {
      await t.runAsync(m.hangUp);
      await t.runAsync(_flush);
      await t.pump(const Duration(milliseconds: 100));
    }

    await connect(outgoing: true);
    expect(find.byKey(const Key('call-camera')), findsOneWidget, reason: 'a voice call has the camera button');
    await t.tap(find.byKey(const Key('call-camera')));
    await t.runAsync(_flush);
    await t.pump();
    final c = m.activeCall!;
    expect(e.peer.videoLog, ['add', 'offer']);
    final re = d.last<CallRenegotiateRequest>();
    expect((re.kind, re.sdp), ('offer', 'v=0 video'));
    expect((c.video, c.hasCamera, c.cameraOn, c.speakerOn), (true, true, true, true));
    m.handleEvent(const CallSignalEvent(
        call: _callId, contact: 'Emily', renegotiateKind: 'answer', renegotiateSdp: 'v=0 video answer'));
    await t.runAsync(_flush);
    expect(e.peer.accepted, 'v=0 video answer');
    await end();

    // An older app never answers: the call stays voice only, with a short note
    m.callVideoWait = const Duration(milliseconds: 30);
    await connect(outgoing: true);
    await t.tap(find.byKey(const Key('call-camera')));
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 50)); // the wait for an answer runs out
    await t.pump();
    expect(e.peer.videoLog, ['add', 'offer', 'rollback', 'drop']);
    expect((m.activeCall!.video, m.activeCall!.hasCamera), (false, false));
    expect(find.text(en.callVideoUnsupported(m.activeCall!.contact)), findsOneWidget);
    await end();

    // The other side: the offer is answered, and the picture switches its screen to video
    await connect(outgoing: false);
    m.handleEvent(const CallSignalEvent(
        call: _callId, contact: 'Emily', renegotiateKind: 'offer', renegotiateSdp: 'v=0 video'));
    await t.runAsync(_flush);
    expect(e.peer.answeredOffer, 'v=0 video');
    expect(d.last<CallRenegotiateRequest>().kind, 'answer');
    e.peer.videoStarts.add(null);
    await t.pump();
    expect((m.activeCall!.video, m.activeCall!.hasCamera, m.activeCall!.speakerOn), (true, false, false),
        reason: 'the contact\'s picture does not take the sound off the earpiece');
    expect(t.widget<CallButton>(find.byKey(const Key('call-camera'))).selected, isFalse,
        reason: 'its own camera is one tap away');
    await end();
  });
  test('a remote video track counts only once a frame is decoded: a track with no frames starts nothing', () async {
    var frames = 0;
    var starts = 0;
    final w = RemoteVideoWatch(
        framesDecoded: () async => frames, onStarted: () => starts++, every: const Duration(milliseconds: 5));
    w.trackArrived();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect((w.started, starts), (false, 0), reason: 'a track that sends no frames is not video');
    frames = 3;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect((w.started, starts), (true, 1));
    w
      ..frameRendered()
      ..trackArrived();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(starts, 1, reason: 'once');
    w.close();

    final first = RemoteVideoWatch(framesDecoded: () async => 0, onStarted: () => starts++);
    first.frameRendered();
    expect(first.started, isTrue, reason: 'the renderer\'s first frame is enough');
    first.close();
    final closed = RemoteVideoWatch(
        framesDecoded: () async => 9, onStarted: () => starts++, every: const Duration(milliseconds: 5))
      ..trackArrived()
      ..close();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(closed.started, isFalse);
  });

  testWidgets('a voice call stays voice: no Flip, no own tile, the earpiece and the voice line in the chat; the '
      'contact\'s picture shows without taking the sound to the speaker', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final (m, d, e) = await _screen(t);
    final sys = _System();
    m
      ..attachCallSystem(sys)
      ..callReportLinger = const Duration(seconds: 10);
    await t.runAsync(() async {
      await m.startCall(emily.linkId, video: false);
      m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
      await _flush();
      e.peer.states.add(CallPathState.connected);
    });
    await t.pump();
    expect(find.byKey(const Key('call-flip')), findsNothing, reason: 'a voice call has nothing to flip');
    expect(find.byKey(const Key('call-camera')), findsOneWidget);
    // The contact's picture really arrives (its first decoded frame): shown, but the sound stays on the earpiece
    e.peer.videoStarts.add(null);
    await t.pump();
    final c = m.activeCall!;
    expect((c.video, c.hasCamera, c.speakerOn), (true, false, false));
    expect(sys.screens.last, 'keepOn=true proximity=true', reason: 'dark at the ear, lit when taken away');
    expect(find.byKey(const Key('call-flip')), findsNothing, reason: 'no own camera: still nothing to flip');
    expect(find.byKey(const Key('call-own-video')), findsNothing);
    expect(t.widget<CallButton>(find.byKey(const Key('call-speaker'))).selected, isFalse);
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(m.callLog.first.video, isFalse, reason: 'logged as the voice call the person made');
    await t.tap(find.byKey(const Key('call-quality-close')));
    await t.pump();
    m.forgetCall(_callId); // the fake daemon gives every call the same id

    // The own camera on: Flip appears, and the call is logged as video
    await t.runAsync(() async {
      await m.startCall(emily.linkId, video: true);
      m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
      await _flush();
      e.peer.states.add(CallPathState.connected);
    });
    await t.pump();
    expect(find.byKey(const Key('call-flip')), findsOneWidget);
    await t.tap(find.byKey(const Key('call-camera')));
    await t.runAsync(_flush);
    await t.pump();
    expect(find.byKey(const Key('call-flip')), findsNothing, reason: 'the camera is off');
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(m.callLog.first.video, isTrue);
    await t.tap(find.byKey(const Key('call-quality-close')));
    await t.pump();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('after a call that connected, Call report and Close stay until Close or the report linger (15 s), '
      'longer than an ordinary end', (t) async {
    final (m, d, e) = await _screen(t);
    expect(AppModel(connector: (_) => d, socketPath: d.socketPath, live: false).callReportLinger,
        const Duration(seconds: 15));
    m
      ..callEndLinger = const Duration(milliseconds: 20)
      ..callReportLinger = const Duration(milliseconds: 400);
    Future<void> callAndEnd() async {
      await t.runAsync(() async {
        await m.startCall(emily.linkId, video: false);
        m.handleEvent(const CallSignalEvent(call: _callId, contact: 'Emily', answerSdp: _answer));
        await _flush();
        e.peer.states.add(CallPathState.connected);
        await m.hangUp();
        await _flush();
      });
      await t.pump();
    }

    await callAndEnd();
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
    await t.pump();
    expect(find.byKey(const Key('call-quality-report')), findsOneWidget, reason: 'still there after the ordinary end');
    expect(find.byKey(const Key('call-quality-close')), findsOneWidget);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 400)));
    await t.pump();
    expect(find.byKey(const Key('call-screen')), findsNothing, reason: 'gone after the report linger');

    await callAndEnd();
    await t.tap(find.byKey(const Key('call-quality-close')));
    await t.pump();
    expect(find.byKey(const Key('call-screen')), findsNothing, reason: 'Close closes at once');
  });

  testWidgets('an incoming call the system rings (CallKit, its banner over the open app) shows no second ring '
      'screen; answered, the app\'s call screen comes; refused by the system, the app\'s screen rings', (t) async {
    final (m, d, e) = await _screen(t);
    final sys = _System();
    m.attachCallSystem(sys);
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    await t.pump();
    await t.runAsync(_flush);
    await t.pump();
    expect(sys.log, ['incoming ${emily.label} video=false']);
    expect(find.byKey(const Key('call-screen')), findsNothing, reason: 'the system\'s ring is the only one');
    sys.userAnswers(_callId);
    await t.runAsync(_flush);
    await t.pump();
    expect(find.byKey(const Key('call-screen')), findsOneWidget);
    expect(find.byKey(const Key('call-hangup')), findsOneWidget);
    await t.runAsync(m.hangUp);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));

    // Do Not Disturb or the system's limits: the system does not ring, the app's screen does
    final refusing = _System()..rings = false;
    m.attachCallSystem(refusing);
    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    await t.runAsync(_flush);
    await t.pump();
    expect(find.byKey(const Key('call-screen')), findsOneWidget);
    expect(find.byKey(const Key('call-accept')), findsOneWidget);
    await t.runAsync(m.declineCall);
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
  });

  testWidgets('Android: the app\'s screen rings with the phone\'s ringtone and the call notification in the person\'s '
      'language; Accept answers in the app; Decline on the notification ends the call', (t) async {
    final (m, d, e) = await _screen(t);
    const ch = MethodChannel('antenna/calls');
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ch, (c) async {
      calls.add(c);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(ch, null));
    final l = l10nFor('en');
    m.attachCallSystem(AndroidCallSystem(() => l));

    m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
    await t.runAsync(_flush);
    await t.pump();
    expect(find.byKey(const Key('call-accept')), findsOneWidget, reason: 'the app\'s own screen rings on Android');
    final ring = calls.singleWhere((c) => c.method == 'incoming');
    expect(ring.arguments, {
      'id': _callId,
      'name': emily.label,
      'video': false,
      'title': l.callIncomingVoice,
      'accept': l.callAccept,
      'decline': l.callDecline,
      'channel': l.navCalls,
    });
    expect(calls.where((c) => c.method == 'ongoing'), isEmpty, reason: 'nothing holds the microphone before an answer');

    await t.tap(find.byKey(const Key('call-accept')));
    await t.runAsync(_flush);
    await t.pump();
    expect(calls.map((c) => c.method), contains('stopRinging'));
    expect(find.byKey(const Key('call-hangup')), findsOneWidget, reason: 'the app answered by itself');

    // Decline (or End) on the call notification: the native side tells the app, which ends the call
    await t.runAsync(() => messenger.handlePlatformMessage(
        'antenna/calls', const StandardMethodCodec().encodeMethodCall(const MethodCall('end', {'id': _callId})), (_) {}));
    await t.runAsync(_flush);
    await t.pump(const Duration(milliseconds: 100));
    expect(m.activeCall == null || m.activeCall!.over, isTrue, reason: 'the notification\'s End ended the call');
  });

  test('Android: a call\'s ongoing notification and service start once, at the call\'s start, and stop at its end',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const ch = MethodChannel('antenna/calls');
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ch, (c) async {
      calls.add(c);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(ch, null));
    final l = l10nFor('ru');
    final sys = AndroidCallSystem(() => l);
    await sys.outgoing('c1', 'Emily', video: true);
    await sys.connected('c1');
    expect(calls.map((c) => c.method), ['ongoing']);
    expect(calls.single.arguments, {
      'id': 'c1',
      'name': 'Emily',
      'video': true,
      'title': l.callIncomingVideo,
      'end': l.callEnd,
      'channel': l.navCalls,
    });
    expect(await sys.answer('c1'), isFalse, reason: 'the app answers itself');
    await sys.ended('c1', 'ended');
    expect(calls.last.method, 'end');
    // A call this side never knew gets no notification
    calls.clear();
    await sys.connected('unknown');
    expect(calls, isEmpty);
  });

  // A call a background read rang while the node was locked (AndroidCallSystem.ringFromBackground): the person taps
  // Accept or Decline on its notification before the app is unlocked and knows the call. The tap is kept and carried
  // out once the call rings in the app, instead of being lost (an answer) or ringing again (a decline).
  group('Android: a tap on a background ring\'s notification before the app knows the call', () {
    late List<MethodCall> calls;
    late TestDefaultBinaryMessenger messenger;
    const ch = MethodChannel('antenna/calls');

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      calls = <MethodCall>[];
      messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(ch, (c) async {
        calls.add(c);
        return null;
      });
    });
    tearDown(() => messenger.setMockMethodCallHandler(ch, null));

    Future<void> tap(String method) => messenger.handlePlatformMessage(
        'antenna/calls', const StandardMethodCodec().encodeMethodCall(MethodCall(method, {'id': _callId})), (_) {});

    test('Decline: the call is declined to the caller once the app sees it, without ringing again', () async {
      final (m, d, _) = await _model();
      final l = l10nFor('en');
      final sys = AndroidCallSystem(() => l);
      m.attachCallSystem(sys);
      await sys.ringFromBackground(_callId, emily.label, video: false);
      expect(calls.single.arguments, containsPair('timeoutMs', AndroidCallSystem.backgroundRingMs));
      calls.clear();

      await tap('end');
      await _flush();
      expect(d.sent.whereType<CallHangupRequest>(), isEmpty, reason: 'the locked app does not know the call yet');

      // Unlocked: the app reads the call, which still rings at the core
      m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
      await _flush();
      expect(calls.where((c) => c.method == 'incoming'), isEmpty, reason: 'the declined call does not ring again');
      final h = d.last<CallHangupRequest>();
      expect((h.call, h.reason), (_callId, 'declined'));
      expect(m.activeCall == null || m.activeCall!.over, isTrue);

      // Only once: the next call with another id rings as usual
      calls.clear();
      expect(await sys.incoming('ffffffffffffffffffffffffffffffff', 'Jordan', video: false), isFalse);
      expect(calls.map((c) => c.method), ['incoming']);
    });

    test('Accept: the call is answered once the app sees it; a Decline after it wins', () async {
      final (m, d, _) = await _model();
      final l = l10nFor('en');
      final sys = AndroidCallSystem(() => l);
      m.attachCallSystem(sys);

      await tap('answer');
      await _flush();
      m.handleEvent(CallEvent(d.info(CallPhase.incoming, outgoing: false, offer: _offer)));
      await _flush();
      expect(calls.where((c) => c.method == 'incoming'), isEmpty, reason: 'answered: no ring');
      expect(d.sent.whereType<CallAnswerRequest>(), hasLength(1), reason: 'the app answered the call itself');

      // Accept, then Decline on the same notification before the unlock: declined, not answered
      final (m2, d2, _) = await _model();
      final sys2 = AndroidCallSystem(() => l);
      m2.attachCallSystem(sys2);
      await tap('answer');
      await tap('end');
      await _flush();
      m2.handleEvent(CallEvent(d2.info(CallPhase.incoming, outgoing: false, offer: _offer)));
      await _flush();
      expect(d2.sent.whereType<CallAnswerRequest>(), isEmpty);
      expect(d2.last<CallHangupRequest>().reason, 'declined');
    });
  });
}
