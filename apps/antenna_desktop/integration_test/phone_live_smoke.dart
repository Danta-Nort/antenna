// SPDX-License-Identifier: AGPL-3.0-only
// The release smoke of the phone app's conversation, on the phone's own screens against a real node on the other side
// (`live_peer.py`, which plays the other side's turns when this side asks with a step file). What a person checks before
// a build goes out, each with an assertion and, with ANTENNA_LIVE_SHOTS, a screenshot to look at:
//  A. Two short texts each way: mine at the right edge in the brand blue with a delivery mark on every one, theirs at
//     the left edge on a fill clearly lighter than the dark background (docs/CHECKLIST.md "The look of a
//     conversation").
//  B. A text of about 2,000 characters reads whole; one past 4,096 is cut with "Read more", which opens the rest in the
//     same bubble without a sheet or a page.
//  D. Two photos and a voice note from the other side read as one group, the voice note under the album; the phone's
//     own two photos and voice note go through its send review and read the same on its side. A simulator has no
//     microphone a test may use: the recorder's file is a real voice note the driver made (ffmpeg), and everything
//     after the recorder (the review's hold-to-record, the send, the bubble) is the app's own.
//  C. The photo viewer dragged half a page: the two photos apart with the background between them, solid black, no
//     chat showing through; then at rest after the release.
// A notification (E) is not part of this run: the notification extension reads the app's own data folder and the
// phone's mailbox on a server, and the live test's node lives in a temporary folder without one.
part of 'phone_live_test.dart';

/// The texts `live_peer.py` expects from the phone and sends back (SMOKE_MINE, SMOKE_THEIRS there).
const _smokeMine = ['Hi! Are you home?', 'Bringing the photos'];
const _smokeTheirs = ['Yes, come in', 'Great, thanks!'];

/// The screenshots of this run (ANTENNA_LIVE_SHOTS): on an iPhone simulator `ios/live-sim.sh` takes each with
/// `simctl io screenshot`, elsewhere the test draws its own frame.
const _shots = bool.fromEnvironment('ANTENNA_LIVE_SHOTS');

/// A wait timed out and its screen was saved (`failed.png`): once per run.
var _failed = false;

/// What the smoke found wrong that does not stop the rest of the run (each is reported, and the test fails at its end).
final _problems = <String>[];

void _check(bool ok, String problem) {
  if (ok) return;
  _problems.add(problem);
  _say('PROBLEM $problem');
}

/// The run's folder next to the code file, where the driver looks for the step files and puts the phone's voice note.
Directory get _runDir => File(_codeFile).parent;

/// Where this side writes its requests: the run's folder, or the app's own temporary folder when the simulator's app
/// may not write outside its container (`ios/live-sim.sh` moves them over).
Directory _outDir() {
  try {
    File('${_runDir.path}/.probe').writeAsStringSync('probe');
    return _runDir;
  } on FileSystemException {
    return Directory('${Directory.systemTemp.path}/live')..createSync(recursive: true);
  }
}

/// Asks the driver for its next turn.
void _step(String name) {
  File('${_outDir().path}/step-$name').writeAsStringSync(name);
  _say('step $name');
}

Future<void> _shot(WidgetTester t, String name) async {
  // The keyboard down, as a person reading the chat has it
  FocusManager.instance.primaryFocus?.unfocus();
  // Let the frame land first: a screenshot of the simulator shows what was last presented.
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await t.pump();
  }
  if (!_shots) return;
  if (!Platform.isIOS) {
    final img = await captureImage(find.byType(MaterialApp).evaluate().first);
    final png = await img.toByteData(format: ui.ImageByteFormat.png);
    final dir = Directory('${_runDir.path}/shots')..createSync(recursive: true);
    File('${dir.path}/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
    _say('shot $name');
    return;
  }
  final dir = _outDir();
  final ok = File('${dir.path}/$name.ok');
  if (ok.existsSync()) ok.deleteSync();
  File('${dir.path}/$name.req').writeAsStringSync(name);
  final sw = Stopwatch()..start();
  while (!ok.existsSync()) {
    if (sw.elapsed > const Duration(seconds: 60)) fail('no screenshot for $name');
    await Future<void>.delayed(const Duration(milliseconds: 16));
    await t.pump();
  }
  _say('shot $name: ${ok.readAsStringSync().trim()}');
}

/// The phone's photo picker: the paths given, in their order (one multi-select).
final class _PickedMany implements MediaManyPicker {
  const _PickedMany(this.paths);
  final List<String> paths;

  @override
  Future<List<String>> pickMany() async => paths;
}

/// The iPhone's recorder with a real voice note for its take: a simulator's microphone is the Mac's, which a test may
/// not use. It plays nothing (tests are silent).
final class _RecordedVoice implements VoiceNotes {
  _RecordedVoice(this.take);

  /// A real MPEG-4 audio file (AAC), copied as the recording.
  final String take;
  final _levels = StreamController<double>.broadcast();
  final _playback = StreamController<VoicePlayerState>.broadcast();

  @override
  Future<MicPermission> permission() async => MicPermission.granted;

  @override
  Future<bool> requestPermission() async => true;

  @override
  Future<void> openSettings() async {}

  @override
  Future<bool> canTranscribe() async => false;

  @override
  Stream<VoiceWords> get words => const Stream.empty();

  @override
  Stream<VoiceLanguage> get listening => const Stream.empty();

  @override
  Stream<VoiceDownloadProgress> get downloads => const Stream.empty();

  @override
  Future<List<VoiceLanguage>> languages({String? ui}) async => const [];

  @override
  Future<VoiceLanguage?> relisten(String lang) async => null;

  @override
  Future<VoiceRecognised?> recognise(String path, String lang, {String? chat, String? ui}) async => null;

  @override
  Future<void> download(String lang) async => throw const VoiceDownloadFailed(VoiceDownloadFailure.other);

  @override
  Future<void> start(String path, {String? listenIn, String? chat}) async {
    File(take).copySync(path);
    for (var i = 0; i < 6; i++) {
      _levels.add((i % 3) / 2);
    }
  }

  @override
  Stream<double> get levels => _levels.stream;

  @override
  Future<VoiceTake> stop() async => VoiceTake(durationMs: 3000, levels: [for (var i = 0; i < 48; i++) (i % 12) / 11]);

  @override
  Future<void> cancel() async {}

  @override
  Future<void> play(String path, {required String id, double rate = 1, int fromMs = 0}) async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  Future<void> seek(int ms) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> stopPlaying() async {}

  @override
  Stream<VoicePlayerState> get playback => _playback.stream;

  @override
  Future<void> takeAudio() async {}

  @override
  Future<void> releaseAudio() async {}
}

/// WCAG's contrast ratio of two colours.
double _contrast(Color a, Color b) {
  final la = a.computeLuminance(), lb = b.computeLuminance();
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// The fill of the bubble around [words]: the nearest decorated box with a colour.
Color _fillAround(WidgetTester t, Finder words) {
  for (final e
      in find
          .ancestor(of: words, matching: find.byWidgetPredicate((w) => w is DecoratedBox || w is Container))
          .evaluate()) {
    final w = e.widget;
    final deco = w is DecoratedBox ? w.decoration : (w is Container ? w.decoration : null);
    if (deco is BoxDecoration && deco.color != null) return deco.color!;
  }
  fail('no fill around ${words.describeMatch(Plurality.one)}');
}

Finder _keyed(String prefix) =>
    find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith(prefix));

/// Brings [f] into the chat's view at [alignment] (0 the top of the list's viewport, 1 its bottom). The chat builds
/// only the rows near the screen: an older one is reached by dragging the list down, as a person scrolls up to it.
/// [newer]: the row is below what the screen shows (dragged up to).
Future<void> _show(WidgetTester t, Finder f, {double alignment = 0.5, bool newer = false}) async {
  for (var i = 0; i < 40 && f.evaluate().isEmpty; i++) {
    await t.drag(find.byKey(const Key('chat-messages')), Offset(0, newer ? -300 : 300));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await t.pump();
  }
  if (f.evaluate().isEmpty) fail('not in the chat: ${f.describeMatch(Plurality.one)}');
  await Scrollable.ensureVisible(t.element(f.first), alignment: alignment);
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await t.pump();
  }
}

/// Down to the newest message, as a person taps the arrow when something new came below.
Future<void> _toBottom(WidgetTester t) async {
  final jump = find.byKey(const Key('chat-jump-bottom-tap'));
  if (jump.hitTestable().evaluate().isNotEmpty) {
    await t.tap(jump.hitTestable().first);
    for (var i = 0; i < 16; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await t.pump();
    }
  }
}

/// [_until] [cond], going down to the newest message whenever the jump button says something new came below.
Future<void> _untilBelow(WidgetTester t, bool Function() cond, String what) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(minutes: 3)) {
      await _until(t, cond, what, timeout: Duration.zero);
    }
    await _toBottom(t);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await t.pump();
  }
}

Future<void> _releaseSmoke(WidgetTester t, AppModel model, Directory root) async {
  final link = model.contacts.firstWhere((c) => c.label == _peerLabel).linkId;
  // The conversation's own box: the whole phone screen, or its pane beside the chat list on a wide screen (Linux)
  Rect pane() => t.getRect(find.byKey(const Key('chat-messages')));
  ChatEntry? byText(bool Function(String) match) =>
      model.chats[link]?.entries.where((e) => !e.isFile && match(e.text)).lastOrNull;

  // A: two short texts each way.
  for (final text in _smokeMine) {
    final field = find.byKey(const Key('composer'));
    await _type(t, field, text);
    // Once the chat has scrolled for a new message the field has given up the keyboard, and the test's typing then
    // reaches no field: the words go into the field's own controller, as a keyboard puts them there.
    final words = t.widget<TextField>(field).controller!;
    if (words.text != text) words.text = text;
    await _tap(t, find.byKey(const Key('send')));
  }
  await _until(
    t,
    () => _smokeTheirs.every((s) {
      final e = byText((x) => x == s);
      return e != null && find.byKey(Key('bubble-text-${e.id}')).evaluate().isNotEmpty;
    }),
    'the two short answers',
    timeout: const Duration(minutes: 3),
  );
  await _until(
    t,
    () => model.chats[link]!.entries.where((e) => e.outgoing && !e.isFile).every((e) => e.delivery != null),
    'a delivery state on every message of mine',
  );
  await _toBottom(t);
  await _shot(t, 'A-chat');
  for (final text in [..._smokeMine, ..._smokeTheirs]) {
    final e = byText((s) => s == text)!;
    final r = t.getRect(find.byKey(Key('bubble-text-${e.id}')));
    if (e.outgoing) {
      expect(r.right, greaterThan(pane().right - 60), reason: 'mine "$text" at the right edge ($r in ${pane()})');
    } else {
      expect(r.left, lessThan(pane().left + 60), reason: 'theirs "$text" at the left edge ($r in ${pane()})');
    }
    final fill = _fillAround(t, find.byKey(Key('bubble-text-${e.id}')));
    if (e.outgoing) {
      expect(fill, XColors.outFill, reason: 'mine "$text" in the brand blue');
    } else {
      expect(
        fill.computeLuminance(),
        greaterThan(XColors.bg1.computeLuminance()),
        reason: 'theirs "$text" lighter than the background',
      );
      expect(
        _contrast(fill, XColors.bg1),
        greaterThanOrEqualTo(1.3),
        reason: 'theirs "$text" clearly apart from the background: $fill on ${XColors.bg1}',
      );
    }
  }
  var marks = 0;
  for (final e in model.chats[link]!.entries.where((e) => e.outgoing && !e.isFile)) {
    final row = find.byKey(Key('message-row-${e.id}'));
    if (row.evaluate().isEmpty) continue;
    expect(
      find.descendant(of: row, matching: find.byType(DeliveryMark)),
      findsOneWidget,
      reason: 'a mark on my "${e.text}" (${e.delivery})',
    );
    marks++;
  }
  expect(marks, greaterThanOrEqualTo(_smokeMine.length), reason: 'my short texts are on the screen with their marks');
  _say('A: sides, fills and $marks marks checked');

  // B: a long text whole, a very long one cut and opened in its own bubble.
  _step('B');
  await _until(
    t,
    () => byText((s) => s.startsWith('Line 1:')) != null && byText((s) => s.startsWith('Point 1:')) != null,
    'the long texts',
    timeout: const Duration(minutes: 3),
  );
  await _toBottom(t);
  final long = byText((s) => s.startsWith('Point 1:'))!;
  final veryLong = byText((s) => s.startsWith('Line 1:'))!;
  _say('B: texts of ${long.text.length} and ${veryLong.text.length} characters');
  await _show(t, find.byKey(Key('bubble-text-${long.id}')), alignment: 0.9);
  expect(find.byKey(Key('read-more-${long.id}')), findsNothing, reason: 'about 2,000 characters read whole');
  expect(
    find.descendant(
      of: find.byKey(Key('bubble-text-${long.id}')),
      matching: find.textContaining('Point 22:', findRichText: true),
    ),
    findsWidgets,
    reason: "the long text's last line is in its bubble",
  );
  final more = find.byKey(Key('read-more-${veryLong.id}'));
  await _show(t, more, alignment: 0.75, newer: true);
  final bubble = find.byKey(Key('bubble-text-${veryLong.id}'));
  expect(
    find.descendant(of: bubble, matching: find.textContaining('Line 56:', findRichText: true)),
    findsNothing,
    reason: 'the very long text is cut',
  );
  await _shot(t, 'B-long-before');
  final route = ModalRoute.of(t.element(bubble));
  final row = t.element(find.byKey(Key('message-row-${veryLong.id}')));
  final before = t.getRect(bubble);
  await _tap(t, more);
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await t.pump();
  }
  await _shot(t, 'B-long-after');
  expect(more, findsNothing, reason: '"Read more" is gone once opened');
  expect(
    find.descendant(of: bubble, matching: find.textContaining('Line 56:', findRichText: true)),
    findsWidgets,
    reason: 'the rest opened in the same bubble',
  );
  expect(
    identical(t.element(find.byKey(Key('message-row-${veryLong.id}'))), row),
    isTrue,
    reason: 'the same message row, not a new one',
  );
  expect(ModalRoute.of(t.element(bubble)), same(route), reason: 'no page pushed');
  expect(route?.isCurrent, isTrue, reason: 'no sheet or page above the chat');
  // The reader stays where they were: the words above "Read more" keep their place (give or take the button's row)
  // and the rest continues below them, as Telegram and Signal open a long message. A bubble that grows from its bottom edge instead puts its last
  // lines on the screen and the place where reading stopped thousands of characters above.
  final after = t.getRect(bubble);
  _check(
    (after.top - before.top).abs() < 100,
    'B: "Read more" keeps the reading place: the bubble\'s top moved from ${before.top} to ${after.top}',
  );
  _say('B: whole, cut, opened in place');

  // D: two photos and a voice note from the other side, one group.
  _step('D');
  bool theirs(FileInfo f, String name) => f.incoming && f.name == name;
  String? pictureKey(String name) {
    final f = model.files.values.where((f) => theirs(f, name)).firstOrNull;
    return f == null ? null : 'chat-picture-img-${f.id.substring(0, 8)}';
  }

  await _until(
    t,
    () => model.files.values.any((f) => f.incoming && isVoiceNote(f)),
    'their voice note offered',
    timeout: const Duration(minutes: 3),
  );
  await _untilBelow(t, () {
    final keys = [pictureKey('album-1.jpg'), pictureKey('album-2.jpg')];
    if (keys.contains(null)) return false;
    return keys.every((k) => find.byKey(Key(k!)).evaluate().isNotEmpty) &&
        _keyed('voice-caption-').evaluate().isNotEmpty;
  }, 'their two photos drawn with the voice note under them');
  final theirGroup = find.ancestor(
    of: find.byKey(Key(pictureKey('album-1.jpg')!)),
    matching: find.byKey(const Key('album-caption')),
  );
  expect(theirGroup, findsOneWidget, reason: 'their photos and voice note are one group');
  expect(
    find.descendant(of: theirGroup, matching: find.byKey(Key(pictureKey('album-2.jpg')!))),
    findsOneWidget,
    reason: 'both their photos in the one album',
  );
  expect(
    find.descendant(of: theirGroup, matching: _keyed('voice-caption-')),
    findsOneWidget,
    reason: 'their voice note under the album',
  );
  await _show(t, theirGroup, alignment: 0.5);
  expect(t.getRect(theirGroup).left, lessThan(pane().left + 60), reason: 'their group on the left');
  await _shot(t, 'D-album-voice');
  _say('D: their photos and voice note as one group');

  // D, the phone's side: two photos picked at once, then a voice note held on the review's microphone.
  final assets = '$_media/../../../../../apps/antenna_desktop/test/goldens/assets';
  final picked = [
    for (final (i, n) in ['photo_wide.jpg', 'photo_square.jpg'].indexed)
      (File('${root.path}/mine-${i + 1}.jpg')..writeAsBytesSync(File('$assets/$n').readAsBytesSync())).path,
  ];
  final take = File('${_runDir.path}/voice-phone.m4a');
  await _until(t, () => take.existsSync(), "the driver's voice note for the phone's recorder");
  final keepVoice = PhoneComposerExtras.voice, keepFolder = VoiceFolder.instance;
  PhoneComposerExtras.voice = _RecordedVoice(take.path);
  VoiceFolder.instance = VoiceFolder('${root.path}/voice');
  MediaManyPicker.instance = _PickedMany(picked);
  try {
    await _tap(t, find.byKey(const Key('attach')));
    await _until(t, () => find.byKey(const Key('review-mic')).evaluate().isNotEmpty, 'the microphone in the review');
    await _shot(t, 'D-review');
    final hold = await t.startGesture(t.getCenter(find.byKey(const Key('review-mic'))));
    final sw = Stopwatch()..start();
    while (sw.elapsed < const Duration(milliseconds: 2500)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await t.pump();
    }
    await hold.up();
    await _until(t, () => find.byKey(const Key('review')).evaluate().isEmpty, 'the review sent and closed');
  } finally {
    MediaManyPicker.instance = null;
  }
  bool mine(FileInfo f, String name) => !f.incoming && f.name == name;
  await _until(
    t,
    () =>
        model.files.values.any((f) => mine(f, 'mine-1.jpg')) &&
        model.files.values.any((f) => mine(f, 'mine-2.jpg')) &&
        model.files.values.any((f) => !f.incoming && isVoiceNote(f)),
    'my photos and voice note sent',
    timeout: const Duration(minutes: 2),
  );
  PhoneComposerExtras.voice = keepVoice;
  VoiceFolder.instance = keepFolder;
  await _untilBelow(t, () {
    final f = model.files.values.where((f) => mine(f, 'mine-1.jpg')).firstOrNull;
    if (f == null) return false;
    final pic = find.byKey(Key('chat-picture-img-${f.id.substring(0, 8)}'));
    final group = find.ancestor(of: pic, matching: find.byKey(const Key('album-caption')));
    return group.evaluate().isNotEmpty &&
        find.descendant(of: group, matching: _keyed('voice-caption-')).evaluate().isNotEmpty;
  }, 'my photos with my voice note under them');
  final myPic = find.byKey(
    Key('chat-picture-img-${model.files.values.firstWhere((f) => mine(f, 'mine-1.jpg')).id.substring(0, 8)}'),
  );
  final myGroup = find.ancestor(of: myPic, matching: find.byKey(const Key('album-caption')));
  await _until(
    t,
    () => model.chats[link]!.entries.where((e) => e.outgoing).every((e) => e.delivery != null),
    'a delivery state on my photos and voice note',
  );
  await _show(t, myGroup, alignment: 0.5);
  expect(t.getRect(myGroup).right, greaterThan(pane().right - 60), reason: 'my group on the right');
  expect(
    find.descendant(of: myGroup, matching: find.byType(DeliveryMark)),
    findsOneWidget,
    reason: 'one mark on my photos with the voice note',
  );
  await _shot(t, 'D-album-voice-mine');
  _say('D: my photos and voice note as one group, sent through the review');

  // C: the viewer, dragged half a page.
  await _show(t, theirGroup, alignment: 0.5);
  await _tap(t, find.byKey(Key(pictureKey('album-1.jpg')!)));
  await _until(t, () => find.byKey(const Key('image-viewer-pages')).evaluate().isNotEmpty, 'the viewer');
  for (var i = 0; i < 16; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await t.pump();
  }
  Color backdrop() => (t.widget<ColoredBox>(find.byKey(const Key('image-viewer-backdrop')))).color;
  Rect? painted(int i) {
    final page = find.byKey(ValueKey('photo-page-$i'));
    if (page.evaluate().isEmpty) return null;
    return t.getRect(find.descendant(of: page, matching: find.byType(ClipRect)).first);
  }

  // The viewer's screen (its pager is wider by the gap between pages)
  final screen = t.getRect(find.byKey(const Key('image-viewer-backdrop')));
  final g = await t.startGesture(Offset(screen.left + screen.width * 0.75, screen.center.dy));
  for (var i = 0; i < 20; i++) {
    await g.moveBy(Offset(-screen.width / 2 / 20, 0));
    await Future<void>.delayed(const Duration(milliseconds: 16));
    await t.pump();
  }
  await _shot(t, 'C-viewer-mid');
  expect(backdrop().a, 1.0, reason: 'solid black mid-swipe: nothing of the chat shows through');
  final shown = [for (var i = 0; i < 8; i++) (i, painted(i))]
      .where((p) => p.$2 != null && p.$2!.overlaps(screen))
      .toList();
  expect(shown.length, 2, reason: 'two photos on the screen mid-swipe: $shown');
  expect(
    shown[0].$2!.right,
    lessThanOrEqualTo(shown[1].$2!.left - 1),
    reason: 'the two photos apart, the background between them: $shown',
  );
  await g.up();
  for (var i = 0; i < 24; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await t.pump();
  }
  await _shot(t, 'C-viewer-after');
  expect(backdrop().a, 1.0, reason: 'solid black at rest');
  final rest = [for (var i = 0; i < 8; i++) painted(i)].whereType<Rect>().where((r) => r.overlaps(screen)).toList();
  expect(rest.length, 1, reason: 'one photo at rest: $rest');
  expect(
    (rest.single.left - screen.left).abs(),
    lessThan(1),
    reason: 'the photo at rest fills its page: ${rest.single}',
  );
  _say('C: apart mid-swipe, solid black, one photo at rest');
  await _tap(t, find.byKey(const Key('image-viewer-close')).first);
  await _until(t, () => find.byKey(const Key('image-viewer-pages')).evaluate().isEmpty, 'the viewer closed');

  _say('E: not testable here: the notification extension reads the app\'s own data folder and a mailbox on a server');
  _step('done');
}
