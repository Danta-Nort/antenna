// SPDX-License-Identifier: AGPL-3.0-only
// Goldens for recording a call with everyone's consent (D-176, CONTROL §43) at an iPhone's width, light and dark: the
// question on the asked side over a video call, the Recording pill while it records, the choice after the call, and the
// made video in the chat.

part of 'scenarios.dart';

const _recCall = '0123456789abcdef0123456789abcdef';

/// Twelve and a half minutes into the call: mid-second, so the shown time holds while the frame is drawn.
const _recFor = Duration(minutes: 12, seconds: 34, milliseconds: 500);

RecordingInfo _recInfo(
  String phase, {
  bool byMe = true,
  bool? answered,
  String? dir,
  String? mine,
  String? theirs,
  bool complete = false,
  int? untilMs,
}) => RecordingInfo(
  call: _recCall,
  contact: emily.label,
  linkId: emily.linkId,
  byMe: byMe,
  video: true,
  phase: phase,
  askedMs: 1,
  answered: answered,
  startedMs: switch (phase) {
    RecordPhase.asking => null,
    // Asked three minutes into the call
    RecordPhase.recording => DateTime.now().millisecondsSinceEpoch - (_recFor - const Duration(minutes: 3)).inMilliseconds,
    _ => 1000,
  },
  stoppedMs: phase == RecordPhase.asking || phase == RecordPhase.recording ? null : 1000 + 12 * 60 * 1000,
  dir: dir,
  mine: mine,
  theirs: theirs,
  complete: complete,
  clockInMs: 40,
  untilMs: untilMs,
);

/// This phone's recorder in a frame: plenty of room, nothing written.
final class _ShotRecorder implements CallRecorder {
  @override
  Future<int?> freeBytes(String dir) async => 64 * 1000 * 1000 * 1000;
  @override
  Stream<void> get failed => const Stream.empty();
  @override
  Stream<bool> get screenCaptured => const Stream.empty();
  @override
  Future<void> start({required String dir, required bool video}) async {}
  @override
  Future<void> stop({int? clockInMs}) async {}
  @override
  Future<String> compose({
    required String dir,
    required String left,
    required String right,
    required double deltaMs,
  }) async => '$dir/call.mov';
  @override
  Future<Float32List?> pcm(String path, {required int sampleRate, required int seconds}) async => null;
  @override
  Future<void> share(List<String> paths) async {}
}

/// The made video's first frame: a warm room with a window, drawn in plain Dart.
final class _ShotPoster implements MediaShow {
  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async =>
      MediaRender(bytes: plainPng(320, 180, rgb: 0x5B6E8C), width: 1920, height: 1080, durationMs: 754000);
  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<AppModel> _recModel() async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true
    ..callRecorder = _ShotRecorder()
    ..callEndLinger = Duration.zero;
  await m.connect();
  return m;
}

/// A video call with Emily, connected [_recFor] ago.
void _recInCall(AppModel m) {
  m.activeCall =
      ActiveCall(
          linkId: emily.linkId,
          contact: emily.label,
          outgoing: true,
          video: true,
          stage: CallStage.connected,
          id: _recCall,
        )
        ..canRecord = true
        ..connectedAt = DateTime.now().subtract(_recFor);
  m.safeNotify();
}

Future<void> _recFrame(WidgetTester t, AppModel m, {required bool dark, bool chat = false}) async {
  XColors.palette = XPalette.light;
  t.view.physicalSize = _phoneSize * shotDpr;
  t.view.devicePixelRatio = shotDpr;
  addTearDown(t.view.reset);
  await t.pumpWidget(
    XApp(
      model: m,
      appearance: dark ? Appearance(initial: ThemeChoice.dark) : null,
      home: const PhoneHome(platform: _phoneOf),
    ),
  );
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
  if (chat) {
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
  }
}

/// Ends the call and its recording, so no tick of the call screen or the recorder outlives the frame.
Future<void> _recEnd(WidgetTester t, AppModel m) async {
  m.activeCall = null;
  m.handleEvent(RecordingEvent(_recInfo(RecordPhase.discarded, mine: 'discard')));
  m.safeNotify();
  await t.pump(const Duration(milliseconds: 400));
}

void _defineRecordingScenarios() {
  for (final dark in [false, true]) {
    String n(String base) => dark ? '${base}_dark' : base;

    final question = n('107_record_question');
    _s(question, (t) async {
      final m = await _recModel();
      await _recFrame(t, m, dark: dark);
      _recInCall(m);
      m.handleEvent(
        RecordingEvent(
          _recInfo(RecordPhase.asking, byMe: false, untilMs: DateTime.now().millisecondsSinceEpoch + 42500),
        ),
      );
      await t.pump();
      expect(find.byKey(const Key('record-question')), findsOneWidget);
      await _snap(t, question);
      await _recEnd(t, m);
    });

    final pill = n('108_record_indicator');
    _s(pill, (t) async {
      final m = await _recModel();
      await _recFrame(t, m, dark: dark);
      _recInCall(m);
      m.handleEvent(RecordingEvent(_recInfo(RecordPhase.recording)));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump();
      expect(find.byKey(const Key('record-indicator')), findsOneWidget);
      await _snap(t, pill);
      await _recEnd(t, m);
    });

    final choice = n('109_record_choice');
    _s(choice, (t) async {
      final m = await _recModel();
      // 12 minutes of 1080p HEVC: a sparse file of the size the phone would have, nothing written
      final dir =
          await t.runAsync(() async {
            final d = await Directory.systemTemp.createTemp('rec');
            await Directory('${d.path}/mine').create();
            final f = await File('${d.path}/mine/video.mov').open(mode: FileMode.write);
            await f.truncate(812 * 1024 * 1024);
            await f.close();
            return d;
          }) ??
          (throw StateError('dir'));
      addTearDown(() => dir.deleteSync(recursive: true));
      await _recFrame(t, m, dark: dark);
      m.handleEvent(
        RecordingEvent(
          _recInfo(
            RecordPhase.stopped,
            dir: dir.path,
            untilMs: DateTime.now().millisecondsSinceEpoch + 7 * Duration.millisecondsPerDay,
          ),
        ),
      );
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump();
      expect(find.byKey(const Key('record-choice')), findsOneWidget);
      await _snap(t, choice);
    });

    final ready = n('110_record_ready');
    _s(ready, (t) async {
      final before = MediaShow.instance;
      MediaShow.instance = _ShotPoster();
      addTearDown(() => MediaShow.instance = before);
      final m = await _recModel();
      m.composed[_recCall] = '/d/call.mov';
      m.handleEvent(
        RecordingEvent(_recInfo(RecordPhase.sending, dir: '/d', mine: 'send', theirs: 'send', complete: true)),
      );
      await _recFrame(t, m, dark: dark, chat: true);
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await t.pump();
      expect(find.byKey(const Key('recording-play-$_recCall')), findsOneWidget);
      await _snap(t, ready);
    });
  }
}
