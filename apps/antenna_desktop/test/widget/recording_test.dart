// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (D-176, CONTROL §43) in the app, on the fake daemon with a fake recorder:
// the Record button only where the daemon allows it; "Asking …" with Cancel; the question on the asked side with one
// line per asked kind (voice, camera), where it records and the rule after the call (Allow / Don't allow); a device
// that cannot record answers for the person and says so; capture follows the daemon's `recording` and stops on
// anything else; the indicator with its time and Stop; the notes; the other side's screen capture; after the call the
// choice with the rule said before Send; the chat's recording in each state (waiting, exchanging, ready: the video
// made by itself, Export tracks, Delete; discarded); free space: the asked side without room says it cannot, the
// minutes left count down while recording, and a device about to fill up, or whose recorder stops writing, stops the
// recording for everyone.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/state/recording.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/app_scope.dart';
import 'package:antenna_desktop/ui/calls/record_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final en = l10nFor('en');
const _callId = '0123456789abcdef0123456789abcdef';

class _RecDaemon extends FakeDaemon {
  _RecDaemon() : super(contacts: [emily]);

  final sent = <XRequest>[];
  RecordingInfo Function(XRequest r)? answer;

  @override
  Future<Reply> call(XRequest request) async {
    switch (request) {
      case RecordAskRequest() ||
            RecordConsentRequest() ||
            RecordStopRequest() ||
            RecordDecideRequest():
        sent.add(request);
        return RecordingReply(answer!(request));
      case RecordDeleteRequest():
        sent.add(request);
        return const RecordingsReply([]);
      case RecordScreenRequest():
        sent.add(request);
        return const DoneReply(DaemonState.unknown);
      case RecordingsRequest():
        return const RecordingsReply([]);
      case CallsRequest():
        return const CallsReply([]);
      default:
        return super.call(request);
    }
  }
}

class _Recorder implements CallRecorder {
  final log = <String>[];
  int? free = 50 * 1000 * 1000 * 1000;
  final screen = StreamController<bool>.broadcast(sync: true);
  final failures = StreamController<void>.broadcast(sync: true);

  @override
  Future<int?> freeBytes(String dir) async => free;
  @override
  Stream<void> get failed => failures.stream;
  @override
  Future<void> start({required String dir, required bool video}) async => log.add('start $dir video=$video');
  @override
  Future<void> stop({int? clockInMs}) async => log.add('stop clock=$clockInMs');
  @override
  Stream<bool> get screenCaptured => screen.stream;
  @override
  Future<String> compose({required String dir, required String left, required String right, required double deltaMs}) async {
    log.add('compose ${left.split('/').reversed.skip(1).first} left');
    return '$dir/call.mov';
  }

  @override
  Future<Float32List?> pcm(String path, {required int sampleRate, required int seconds}) async => null;
  @override
  Future<void> share(List<String> paths) async => log.add('share ${paths.length}');
}

RecordingInfo _rec(String phase,
        {bool byMe = true,
        bool video = true,
        bool? answered,
        String? reason,
        String? dir,
        String? mine,
        String? theirs,
        bool complete = false,
        int? untilMs}) =>
    RecordingInfo(
      call: _callId,
      contact: emily.label,
      linkId: emily.linkId,
      byMe: byMe,
      video: video,
      phase: phase,
      askedMs: 1,
      answered: answered,
      startedMs: phase == RecordPhase.asking ? null : 1000,
      stoppedMs: phase == RecordPhase.asking || phase == RecordPhase.recording ? null : 1000 + 12 * 60 * 1000,
      reason: reason,
      dir: dir,
      mine: mine,
      theirs: theirs,
      complete: complete,
      clockInMs: 40,
      untilMs: untilMs,
    );

Future<(AppModel, _RecDaemon, _Recorder)> _model({bool recorder = true}) async {
  final d = _RecDaemon();
  final r = _Recorder();
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..callRecorder = recorder ? r : null
    ..callEndLinger = Duration.zero;
  await m.connect();
  return (m, d, r);
}

/// A running video call with Emily on the model (as the call flow leaves it once connected).
void _inCall(AppModel m, {bool canRecord = true}) {
  m.activeCall = ActiveCall(
      linkId: emily.linkId, contact: emily.label, outgoing: true, video: true, stage: CallStage.connected, id: _callId)
    ..canRecord = canRecord
    ..connectedAt = DateTime.now();
  m.safeNotify();
}

Future<void> _pumpApp(WidgetTester t, AppModel m, {Size size = const Size(1200, 900)}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m));
  await t.pump(const Duration(milliseconds: 400));
}

Future<void> _settle(WidgetTester t) async {
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await t.pump();
}

void main() {
  testWidgets('Record asks the contact; waiting; then it records with the indicator, and Stop stops it', (t) async {
    final (m, d, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    await t.pump();
    expect(find.byKey(const Key('call-record')), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is Semantics && w.properties.label == en.recordStart), findsOneWidget);
    d.answer = (_) => _rec(RecordPhase.asking);
    await t.tap(find.byKey(const Key('call-record')));
    await _settle(t);
    final ask = d.sent.whereType<RecordAskRequest>().single;
    expect(ask.video, isTrue, reason: 'a video call asks for the voice and the camera');
    expect(find.byKey(const Key('record-asking')), findsOneWidget);
    expect(find.text(en.recordAskingName(emily.label)), findsOneWidget);
    expect(find.byKey(const Key('record-cancel')), findsOneWidget, reason: 'the ask can be withdrawn while it waits');
    expect(find.byKey(const Key('call-record')), findsNothing, reason: 'one ask at a time');
    expect(r.log, isEmpty, reason: 'nothing records before everyone agreed');

    // The daemon says everyone agreed: capture starts into the folder it names
    m.handleEvent(RecordingEvent(_rec(RecordPhase.recording, dir: '/data/recordings/$_callId')));
    await _settle(t);
    expect(r.log, ['start /data/recordings/$_callId video=true']);
    expect(find.byKey(const Key('record-indicator')), findsOneWidget);
    expect(find.text(en.recordOn), findsOneWidget);
    expect(find.byKey(const Key('record-time')), findsOneWidget, reason: 'how long it has been recording');

    d.answer = (_) => _rec(RecordPhase.stopped, dir: '/data/recordings/$_callId');
    await t.tap(find.byKey(const Key('record-stop')));
    await _settle(t);
    expect(d.sent.whereType<RecordStopRequest>(), hasLength(1));
    expect(r.log.last, 'stop clock=40', reason: 'the clock sample goes into the timing file');
    expect(find.byKey(const Key('record-indicator')), findsNothing);
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('the indicator says how long is left when space is short; no space: no ask', (t) async {
    final (m, d, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    await t.pump();
    r.free = recordBytesPerSecondVideo * 60 * 20; // 20 minutes
    d.answer = (_) => _rec(RecordPhase.asking);
    await t.tap(find.byKey(const Key('call-record')));
    await _settle(t);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.recording, dir: '/d')));
    await _settle(t);
    expect(find.text(en.recordOnLeft(20)), findsOneWidget);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.stopped, dir: '/d')));
    await _settle(t);

    final (m2, d2, r2) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m2);
    _inCall(m2);
    await t.pump();
    r2.free = recordBytesPerSecondVideo * 60;
    await t.tap(find.byKey(const Key('call-record')));
    await _settle(t);
    expect(d2.sent.whereType<RecordAskRequest>(), isEmpty);
    expect(find.text(en.recordNoticeNoSpace), findsOneWidget);
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('while recording the minutes left count down, and a nearly full device stops it for everyone', (t) async {
    final (m, d, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.recording, byMe: false, dir: '/d')));
    await _settle(t);
    expect(find.text(en.recordOn), findsOneWidget, reason: 'plenty of room: no minutes shown');
    r.free = recordBytesPerSecondVideo * 60 * 20;
    await t.pump(recordSpaceEvery);
    await _settle(t);
    expect(find.text(en.recordOnLeft(20)), findsOneWidget, reason: 'measured again while recording, on this side too');
    r.free = recordBytesPerSecondVideo * 60 * 9;
    await t.pump(recordSpaceEvery);
    await _settle(t);
    expect(find.text(en.recordOnLeft(9)), findsOneWidget, reason: 'it counts down');
    expect(d.sent, isEmpty);

    d.answer = (_) => _rec(RecordPhase.stopped, byMe: false, dir: '/d');
    r.free = recordBytesPerSecondVideo * (recordStopSeconds - 1);
    await t.pump(recordSpaceEvery);
    await _settle(t);
    expect(d.sent.whereType<RecordStopRequest>(), hasLength(1), reason: 'stopped for everyone before the disk is full');
    expect(r.log, ['start /d video=true', 'stop clock=40'], reason: 'the files are finished while there is room');
    expect(find.byKey(const Key('record-indicator')), findsNothing);
    expect(find.text(en.recordNoticeFull), findsOneWidget, reason: 'this person reads why, not just "stopped"');
    await t.pump(recordSpaceEvery * 2);
    await _settle(t);
    expect(d.sent.whereType<RecordStopRequest>(), hasLength(1), reason: 'once; nothing is measured after the stop');
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('a recorder that stops writing in the middle stops the recording for everyone', (t) async {
    final (m, d, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.recording, dir: '/d')));
    await _settle(t);
    d.answer = (_) => _rec(RecordPhase.stopped, dir: '/d');
    r.failures.add(null);
    r.failures.add(null);
    await _settle(t);
    expect(d.sent.whereType<RecordStopRequest>(), hasLength(1));
    expect(r.log.last, 'stop clock=40');
    expect(find.text(en.recordNoticeBroke), findsOneWidget);
    // A stop by the contact still reads as one
    m.handleEvent(RecordingEvent(_rec(RecordPhase.recording, dir: '/d')));
    await _settle(t);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.stopped, dir: '/d')));
    await _settle(t);
    expect(find.text(en.recordNoticeStopped), findsOneWidget);
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('the asked side without room for a few minutes answers that it cannot record, and says why', (t) async {
    final (m, d, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    r.free = recordBytesPerSecondVideo * 60;
    m.handleEvent(RecordingEvent(_rec(RecordPhase.asking, byMe: false)));
    await t.pump();
    d.answer = (_) => _rec(RecordPhase.declined, byMe: false, answered: false);
    await t.tap(find.byKey(const Key('record-allow')));
    await _settle(t);
    final c = d.sent.whereType<RecordConsentRequest>().single;
    expect((c.audio, c.cannot), (false, true), reason: 'the asker reads "the other device can\'t record"');
    expect(find.byKey(const Key('record-question')), findsNothing);
    expect(find.text(en.recordNoticeNoSpace), findsOneWidget);
    expect(r.log, isEmpty);

    // A voice-only ask needs far less room: the same space is enough
    final (m2, d2, r2) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m2);
    _inCall(m2);
    r2.free = recordBytesPerSecondVideo * 60;
    m2.handleEvent(RecordingEvent(_rec(RecordPhase.asking, byMe: false, video: false)));
    await t.pump();
    d2.answer = (_) => _rec(RecordPhase.asking, byMe: false, video: false, answered: true);
    await t.tap(find.byKey(const Key('record-allow')));
    await _settle(t);
    final c2 = d2.sent.whereType<RecordConsentRequest>().single;
    expect((c2.audio, c2.cannot), (true, false));
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('no Record button when the daemon does not allow it, or this device cannot record', (t) async {
    final (m, _, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m, canRecord: false);
    await t.pump();
    expect(find.byKey(const Key('call-hangup')), findsOneWidget);
    expect(find.byKey(const Key('call-record')), findsNothing);
    final (m2, _, _) = await t.runAsync(() => _model(recorder: false)) ?? (throw StateError('model'));
    await _pumpApp(t, m2);
    _inCall(m2);
    await t.pump();
    expect(find.byKey(const Key('call-record')), findsNothing);
  });

  testWidgets('Cancel withdraws the ask for everyone', (t) async {
    final (m, d, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    await t.pump();
    d.answer = (_) => _rec(RecordPhase.asking);
    await t.tap(find.byKey(const Key('call-record')));
    await _settle(t);
    d.answer = (_) => _rec(RecordPhase.declined, reason: 'withdrawn');
    await t.tap(find.byKey(const Key('record-cancel')));
    await _settle(t);
    expect(d.sent.whereType<RecordStopRequest>(), hasLength(1));
    expect(find.byKey(const Key('record-asking')), findsNothing);
    expect(find.byKey(const Key('call-record')), findsOneWidget, reason: 'may ask again');
    expect(find.byKey(const Key('record-note')), findsNothing, reason: 'this side withdrew it: nothing to explain');
  });

  testWidgets('the asked side: each asked kind on its own line, Allow answers yes to both, then it waits for the start',
      (t) async {
    final (m, d, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.asking, byMe: false)));
    await t.pump();
    expect(find.byKey(const Key('record-question')), findsOneWidget);
    expect(find.text(en.recordAskTitle(emily.label)), findsOneWidget);
    expect(find.byKey(const Key('record-kind-voice')), findsOneWidget);
    expect(find.byKey(const Key('record-kind-video')), findsOneWidget);
    expect(find.text(en.recordKindVoice), findsOneWidget);
    expect(find.text(en.recordKindCamera), findsOneWidget);
    expect(find.text(en.recordAskHere('computer')), findsOneWidget);
    expect(find.text(en.recordAskAfter), findsOneWidget, reason: 'the rule after the call, before the answer');
    d.answer = (_) => _rec(RecordPhase.asking, byMe: false, answered: true);
    await t.tap(find.byKey(const Key('record-allow')));
    await _settle(t);
    final c = d.sent.whereType<RecordConsentRequest>().single;
    expect((c.audio, c.video, c.cannot), (true, true, false));
    expect(find.byKey(const Key('record-question')), findsNothing);
    expect(find.byKey(const Key('record-asking')), findsOneWidget);
    expect(r.log, isEmpty, reason: 'a yes alone starts nothing: the daemon says when');
  });

  testWidgets("Don't allow answers no to every kind", (t) async {
    final (m, d, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.asking, byMe: false, video: false)));
    await t.pump();
    expect(find.byKey(const Key('record-kind-voice')), findsOneWidget);
    expect(find.byKey(const Key('record-kind-video')), findsNothing, reason: 'a voice call asks for the voice only');
    d.answer = (_) => _rec(RecordPhase.declined, byMe: false, answered: false, reason: 'you_declined');
    await t.tap(find.byKey(const Key('record-deny')));
    await _settle(t);
    final c = d.sent.whereType<RecordConsentRequest>().single;
    expect((c.audio, c.video), (false, null));
    expect(find.byKey(const Key('record-question')), findsNothing);
  });

  test('the question says, in every language, who asks, each kind, where and the rule', () {
    for (final code in ['en', 'ru', 'de', 'es', 'fr', 'hi', 'it', 'ja', 'ko', 'pl', 'pt', 'tr', 'uk', 'zh']) {
      final l = l10nFor(code);
      expect(l.recordAskTitle('Emily'), contains('Emily'), reason: code);
      expect(l.recordAskingName('Emily'), contains('Emily'), reason: code);
      expect(l.recordKindVoice, isNot(l.recordKindCamera), reason: code);
      final here = {for (final d in ['phone', 'computer']) l.recordAskHere(d)};
      expect(here, hasLength(2), reason: '$code: phone or computer, each said');
      for (final b in [...here, l.recordAskAfter]) {
        expect(b, isNot(contains('{')), reason: code);
        expect(b.trim(), isNotEmpty, reason: code);
      }
    }
  });

  testWidgets('a device that cannot record answers for the person and says why', (t) async {
    final (m, d, _) = await t.runAsync(() => _model(recorder: false)) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    d.answer = (_) => _rec(RecordPhase.declined, byMe: false, answered: false);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.asking, byMe: false)));
    await _settle(t);
    final c = d.sent.whereType<RecordConsentRequest>().single;
    expect((c.audio, c.cannot), (false, true));
    expect(find.byKey(const Key('record-question')), findsNothing);
    expect(find.text(en.recordNoticeUnavailableHere(emily.label)), findsOneWidget);
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets('notes: a no, a device that cannot, no answer; the other side capturing its screen', (t) async {
    final (m, d, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    for (final (reason, text) in [
      ('contact_declined', en.recordNoticeDeclined(emily.label)),
      ('contact_cannot', en.recordNoticeCannot),
      ('no_answer', en.recordNoticeNoAnswer),
    ]) {
      m.handleEvent(RecordingEvent(_rec(RecordPhase.asking)));
      m.handleEvent(RecordingEvent(_rec(RecordPhase.declined, reason: reason)));
      await t.pump();
      expect(find.text(text), findsOneWidget, reason: reason);
      expect(find.byKey(const Key('call-record')), findsOneWidget, reason: 'may ask again');
    }
    m.handleEvent(CallEvent(CallInfo(
        call: _callId,
        contact: emily.label,
        linkId: emily.linkId,
        outgoing: true,
        video: true,
        phase: CallPhase.answered,
        relayOnly: false,
        startedMs: 1,
        canRecord: true,
        contactCapturesScreen: true)));
    await t.pump();
    expect(find.text(en.recordContactScreen(emily.label)), findsOneWidget);
    expect(d.sent, isEmpty);
    await t.pump(const Duration(seconds: 7));
  });

  testWidgets("after the call: the choice with its rule; Send and Don't send", (t) async {
    final (m, d, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    final tmp = await t.runAsync(() async {
          final dir = await Directory.systemTemp.createTemp('rec');
          await Directory('${dir.path}/mine').create();
          await File('${dir.path}/mine/video.mov').writeAsBytes(List.filled(3 * 1024 * 1024, 1));
          return dir;
        }) ??
        (throw StateError('tmp'));
    addTearDown(() => tmp.deleteSync(recursive: true));
    await _pumpApp(t, m);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.stopped, dir: tmp.path)));
    await t.pump();
    expect(find.byKey(const Key('record-choice')), findsOneWidget);
    expect(find.text(en.recordChoiceTitle(emily.label)), findsOneWidget);
    expect(find.text(en.recordChoiceYours('12:00', '3.0 MB')), findsOneWidget);
    expect(find.text(en.recordChoiceRule), findsOneWidget);
    expect(find.text(en.recordChoiceNoRecall), findsOneWidget);
    d.answer = (_) => _rec(RecordPhase.stopped, dir: tmp.path, mine: 'send');
    await t.tap(find.byKey(const Key('record-send')));
    await _settle(t);
    expect(d.sent.whereType<RecordDecideRequest>().single.send, isTrue);
    expect(find.byKey(const Key('record-choice')), findsNothing);

    // Don't send, on another recording
    final (m2, d2, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m2);
    m2.handleEvent(RecordingEvent(_rec(RecordPhase.stopped, dir: tmp.path)));
    await t.pump();
    d2.answer = (_) => _rec(RecordPhase.discarded, mine: 'discard', reason: 'you_discarded');
    await t.tap(find.byKey(const Key('record-dont-send')));
    await _settle(t);
    expect(d2.sent.whereType<RecordDecideRequest>().single.send, isFalse);
    expect(find.byKey(const Key('record-choice')), findsNothing);
  });

  testWidgets('the choice can be put aside and comes back from the chat; it never shows during a call', (t) async {
    final (m, _, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    await t.runAsync(() => m.select(emily.linkId));
    await t.pump(const Duration(milliseconds: 300));
    _inCall(m);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.stopped)));
    await t.pump();
    expect(find.byKey(const Key('record-choice')), findsNothing);
    m.activeCall = null;
    m.safeNotify();
    await t.pump();
    expect(find.byKey(const Key('record-choice')), findsOneWidget);
    await t.tapAt(const Offset(5, 5));
    await t.pump();
    expect(find.byKey(const Key('record-choice')), findsNothing);
    expect(find.byKey(const Key('recording-choose')), findsOneWidget);
    await t.tap(find.byKey(const Key('recording-choose')));
    await t.pump();
    expect(find.byKey(const Key('record-choice')), findsOneWidget);
  });

  testWidgets('the chat: waiting, exchanging, ready (video, tracks, delete), discarded', (t) async {
    final (m, d, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    final tmp = await t.runAsync(() async {
          final dir = await Directory.systemTemp.createTemp('rec');
          for (final side in ['mine', 'theirs']) {
            await Directory('${dir.path}/$side').create();
            await File('${dir.path}/$side/video.mov').writeAsString('v');
          }
          await File('${dir.path}/mine/timing.json').writeAsString('{"start_wall_ms":1000,"clock_in_ms":40}');
          await File('${dir.path}/theirs/timing.json').writeAsString('{"start_wall_ms":1200,"clock_in_ms":60}');
          return dir;
        }) ??
        (throw StateError('tmp'));
    addTearDown(() => tmp.deleteSync(recursive: true));
    await _pumpApp(t, m);
    await t.runAsync(() => m.select(emily.linkId));
    await t.pump(const Duration(milliseconds: 300));
    String state() => t.widget<Text>(find.byKey(const Key('recording-state'))).data!;

    m.handleEvent(RecordingEvent(_rec(RecordPhase.stopped, dir: tmp.path, mine: 'send')));
    await t.pump();
    expect(find.text(en.recordTitle), findsOneWidget);
    expect(state(), en.recordWaitingThem(emily.label));
    m.handleEvent(RecordingEvent(_rec(RecordPhase.sending, dir: tmp.path, mine: 'send', theirs: 'send')));
    await t.pump();
    expect(state(), en.recordExchanging);
    // Everyone's recording is here: the one video is made by itself
    m.handleEvent(RecordingEvent(
        _rec(RecordPhase.sending, dir: tmp.path, mine: 'send', theirs: 'send', complete: true)));
    await t.pump();
    expect(find.byKey(const Key('recording-more')), findsOneWidget, reason: 'Export tracks and Delete under ⋯');
    for (var i = 0; i < 20 && (m.composing.isNotEmpty || !m.composed.containsKey(_callId)); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump();
    }
    await t.pump();
    expect(r.log.where((l) => l.startsWith('compose')), ['compose mine left'],
        reason: 'the side that asked is on the left, on every device');
    expect(find.byKey(const Key('recording-share')), findsOneWidget);
    expect(find.byKey(const Key('recording-make')), findsNothing, reason: 'made already');
    await t.tap(find.byKey(const Key('recording-more')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('recording-tracks')));
    await t.pumpAndSettle();
    await _settle(t);
    expect(r.log.last, 'share 4', reason: 'both sides\' files, for an editor');
    await t.tap(find.byKey(const Key('recording-more')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('recording-delete')));
    await t.pumpAndSettle();
    await _settle(t);
    expect(d.sent.whereType<RecordDeleteRequest>(), hasLength(1));
    expect(find.text(en.recordTitle), findsNothing);

    m.handleEvent(RecordingEvent(_rec(RecordPhase.discarded, reason: 'contact_discarded')));
    await t.pump();
    expect(state(), en.recordDiscarded);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.discarded, reason: 'expired')));
    await t.pump();
    expect(state(), en.recordExpired);
  });

  testWidgets('capture never starts without the daemon, and stops when the recording ends any way', (t) async {
    final (m, _, r) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    await _pumpApp(t, m);
    _inCall(m);
    // An ask, an answer, a decline: no capture
    m.handleEvent(RecordingEvent(_rec(RecordPhase.asking)));
    m.handleEvent(RecordingEvent(_rec(RecordPhase.declined, reason: 'contact_declined')));
    await _settle(t);
    expect(r.log, isEmpty);
    // "recording" without a folder is not a place to write
    m.handleEvent(RecordingEvent(_rec(RecordPhase.recording)));
    await _settle(t);
    expect(r.log, isEmpty);
    m.handleEvent(RecordingEvent(_rec(RecordPhase.recording, dir: '/d')));
    await _settle(t);
    // The call ended: the daemon's stopped stops the capture
    m.handleEvent(RecordingEvent(_rec(RecordPhase.stopped, dir: '/d')));
    await _settle(t);
    expect(r.log, ['start /d video=true', 'stop clock=40']);
    await t.pump(const Duration(seconds: 7));
  });

  test("a recording's files and their receipts are not messages of their own in the chat", () async {
    final (m, _, _) = await _model();
    final call = _rec(RecordPhase.sending, mine: 'send', theirs: 'send', complete: true);
    m.onRecordingEvent(RecordingInfo(
      call: call.call,
      contact: call.contact,
      linkId: call.linkId,
      byMe: true,
      video: true,
      phase: RecordPhase.sending,
      askedMs: 1,
      tracks: const [RecordTrackInfo(mine: false, name: 'video.mov', size: 9, here: true, file: 'f-rec')],
      complete: true,
    ));
    m.files['f-rec'] = FileInfo(
        id: 'f-rec', contact: emily.label, linkId: emily.linkId, direction: 'in', name: 'video.mov', size: 9,
        blake3: 'b', state: 'accepted', createdMs: 1, messageId: 'msg-rec');
    m.files['f-other'] = FileInfo(
        id: 'f-other', contact: emily.label, linkId: emily.linkId, direction: 'in', name: 'photo.jpg', size: 9,
        blake3: 'b', state: 'accepted', createdMs: 1, messageId: 'msg-photo');
    ChatEntry entry(String id, {bool file = true, List<String> refs = const []}) => ChatEntry(
        id: id,
        kind: refs.isEmpty ? EntryKind.incoming : EntryKind.receipt,
        text: '',
        at: DateTime(2026),
        isFile: file,
        receipt: refs.isEmpty
            ? null
            : ReceiptInfo(
                seq: 1, ts: 1, actor: 'owner', action: 'accept_file', decision: 'accepted', reason: '', refs: refs));
    expect(m.hiddenInChat(entry('msg-rec')), isTrue);
    expect(m.hiddenInChat(entry('r1', file: false, refs: ['msg-rec'])), isTrue, reason: 'its receipt too');
    expect(m.hiddenInChat(entry('msg-photo')), isFalse, reason: 'an ordinary file stays');
    expect(m.hiddenInChat(entry('r2', file: false, refs: ['msg-photo'])), isFalse);
    // This side's own sent track, known before the event names its offer: by link, name and size
    m.files['f-mine'] = FileInfo(
        id: 'f-mine', contact: emily.label, linkId: emily.linkId, direction: 'out', name: 'video.mov', size: 9,
        blake3: 'b', state: 'accepted', createdMs: 1, messageId: 'msg-mine');
    expect(m.hiddenInChat(entry('msg-mine')), isTrue);
  });

  testWidgets("on a phone's width the recording is one short row: its frame, the title, then Share and ⋯", (t) async {
    final (m, _, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    m.composed[_callId] = '/d/call.mov';
    m.handleEvent(RecordingEvent(_rec(RecordPhase.sending, dir: '/d', mine: 'send', theirs: 'send', complete: true)));
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: AppScope(model: m, child: Scaffold(body: Column(children: [RecordingsStrip(emily.linkId)]))),
    ));
    await t.pump();
    final tile = find.byKey(const Key('recording-$_callId'));
    expect(tile, findsOneWidget);
    expect(t.getSize(tile).height, lessThan(84), reason: 'one row, like a file in the chat');
    final title = t.getRect(find.text(en.recordTitle));
    expect(title.width, greaterThan(80), reason: 'the title keeps its width');
    final share = t.getRect(find.byKey(const Key('recording-share')));
    final more = t.getRect(find.byKey(const Key('recording-more')));
    expect(share.left, greaterThan(title.right), reason: 'Share at the end of the row');
    expect(more.left, greaterThanOrEqualTo(share.right));
    expect((share.center.dy - title.center.dy).abs(), lessThan(24), reason: 'on the same row');
    expect(more.right, lessThanOrEqualTo(390));
  });

  testWidgets("the made video's first frame stands for the recording and plays it in the app", (t) async {
    final before = MediaShow.instance;
    final os = _Player();
    MediaShow.instance = os;
    addTearDown(() => MediaShow.instance = before);
    final (m, _, _) = await t.runAsync(() => _model()) ?? (throw StateError('model'));
    m.composed[_callId] = '/d/call.mov';
    m.handleEvent(RecordingEvent(_rec(RecordPhase.sending, dir: '/d', mine: 'send', theirs: 'send', complete: true)));
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: AppScope(model: m, child: Scaffold(body: Column(children: [RecordingsStrip(emily.linkId)]))),
    ));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pump();
    final poster = find.byKey(const Key('recording-play-$_callId'));
    expect(poster, findsOneWidget);
    expect(os.posters, ['/d/call.mov']);
    expect(find.descendant(of: poster, matching: find.byType(Image)), findsOneWidget, reason: 'its first frame');
    await t.tap(poster);
    await t.pump();
    expect(os.played, ['/d/call.mov']);
  });
}

final class _Player implements MediaShow {
  final posters = <String>[];
  final played = <String>[];

  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async {
    posters.add(path);
    return MediaRender(bytes: plainPng(32, 18), width: 1920, height: 1080, durationMs: 25000);
  }

  @override
  Future<void> play(String path, {required String title}) async => played.add(path);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
