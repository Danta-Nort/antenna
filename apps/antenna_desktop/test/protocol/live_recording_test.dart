// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (x-control/9, CONTROL §43, PROTOCOL §26.8, D-176) through the windows' state
// against two REAL daemons paired at level 3: a call set up over the link (fixed SDP: the daemons carry signalling,
// not media), the daemon says the call can be recorded (`can_record`); Alice taps Record, Bob's window gets the
// question and allows it; both windows' recorders start only when their daemons say `recording`, into the folders the
// daemons named; Bob stops it for both; after the call both send, and each window ends with the other's files in its
// recording folder (`complete`). A second call where Bob says no: nothing records on either side. The "recorded" tracks
// are real camera media: a contact's track is taken into the recording only when it passes as a person's video with
// the plain tracks our recorders write (D-176 as amended 2026-12-04, D-226); anything else waits for the owner.
// Run: cargo build -p antennad -p antenna-cli, then
//   ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_recording_test.dart
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/state/recording.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';

const _timeout = Duration(seconds: 40);
const _sdp = 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
    'm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n'
    'a=fingerprint:sha-256 AB:CD:EF:01\r\n';

Future<void> _until(bool Function() cond, {Duration timeout = _timeout, String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// The camera fixtures (crates/antenna-files/tests/corpus/media).
File _corpus(String name) => File('${Directory.current.path}/../../crates/antenna-files/tests/corpus/media/$name');

/// Writes what a device "recorded" when the daemon lets it, as the native recorder does: [track], a real camera file.
class _FileRecorder implements CallRecorder {
  _FileRecorder(this.track);
  final List<int> track;
  String? dir;
  final log = <String>[];

  @override
  Future<int?> freeBytes(String dir) async => 1 << 40;
  @override
  Future<void> start({required String dir, required bool video}) async {
    this.dir = dir;
    log.add('start');
    await File('$dir/mine/${video ? 'video.mov' : 'audio.m4a'}').writeAsBytes(track);
  }

  @override
  Future<void> stop({int? clockInMs}) async {
    log.add('stop');
    final d = dir;
    if (d != null) await File('$d/mine/timing.json').writeAsString('{"start_wall_ms":1,"clock_in_ms":$clockInMs}');
  }

  @override
  Stream<bool> get screenCaptured => const Stream.empty();
  @override
  Stream<void> get failed => const Stream.empty();
  @override
  Future<String> compose({required String dir, required String left, required String right, required double deltaMs}) async =>
      '';
  @override
  Future<Float32List?> pcm(String path, {required int sampleRate, required int seconds}) async => null;
  @override
  Future<void> share(List<String> paths) async {}
}

Future<AppModel> _window(XdNode node, CallRecorder rec) async {
  final m = AppModel(connector: XControlClient.new, socketPath: node.socket, factsEvery: const Duration(seconds: 1))
    ..callRecorder = rec;
  await m.connect();
  if (m.phase != Phase.unlocked) expect(await m.unlock(node.password), isNull);
  if (m.phase == Phase.loginRequired) expect(await m.login(node.password), isNull);
  await _until(() => m.subscribed, what: 'subscription');
  return m;
}

/// Alice calls Bob over the daemons and Bob answers; both windows get the call as running (the media is WebRTC's,
/// not under test here).
Future<String> _call(XControlClient ca, XControlClient cb, AppModel a, AppModel b, String bobOnA) async {
  final sw = Stopwatch()..start();
  late CallInfo started;
  while (true) {
    try {
      started = await ca.callStart(bobOnA, video: true, sdp: _sdp);
      break;
    } on XControlException catch (e) {
      if (e.code != XErrorCode.unknownCommand || sw.elapsed > _timeout) rethrow;
      await ca.send(bobOnA, 'hello');
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }
  final id = started.call;
  CallInfo? answered;
  final s2 = Stopwatch()..start();
  while (answered == null) {
    try {
      answered = await cb.callAnswer(id, _sdp);
    } on XControlException catch (_) {
      if (s2.elapsed > _timeout) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
  CallInfo? atAlice;
  await _until(() {
    unawaited(ca.calls().then((l) => atAlice = l.where((c) => c.call == id).firstOrNull));
    return atAlice?.phase == CallPhase.answered;
  }, what: 'answered at Alice');
  expect(atAlice!.canRecord, isTrue, reason: 'both nodes take record/0 and the level is 3');
  for (final (m, info) in [(a, atAlice!), (b, answered)]) {
    m.activeCall = ActiveCall(
        linkId: info.linkId, contact: info.contact, outgoing: info.outgoing, video: true, stage: CallStage.connected, id: id)
      ..canRecord = info.canRecord;
  }
  return id;
}

void main() {
  final antennad = findXd();
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Record, Allow, both record, either stops, both send: each has the other\'s files; a no records nothing',
      () async {
    if (antennad == null) {
      markTestSkipped(noXdReason);
      return;
    }
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad);
    final bob = XdNode('bob', root, antennad);
    await Future.wait([alice.start(), bob.start()]);
    final ca = XControlClient(alice.socket);
    final cb = XControlClient(bob.socket);
    // The camera file the daemon's own recording tests send (`crates/antenna-cli/tests/recording.rs`)
    final track = _corpus('video-hdr.mov').readAsBytesSync();
    final ra = _FileRecorder(track);
    final rb = _FileRecorder(track);
    AppModel? a;
    AppModel? b;
    try {
      await ca.init(alice.password);
      await cb.init(bob.password);
      await openOwnerSession(ca, alice.password);
      await openOwnerSession(cb, bob.password);
      final inv = Events(ca.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'Bob', password: alice.password)));
      final created = await inv.next<InviteCreated>();
      final join = Events(cb.open(JoinRequest(
        link: created.link,
        trust: 3,
        label: 'Alice',
        connectTimeoutMs: 5000,
        password: bob.password,
      )));
      final sas = await inv.next<SasEvent>();
      await join.next<NeedInput>((e) => e.isSasCode);
      join.dialog.input(SasCodeInput(sas.code));
      await inv.next<NeedInput>((e) => e.isConfirm);
      inv.dialog.input(ConfirmInput(true, code: sas.code));
      await join.dialog.result;

      a = await _window(alice, ra);
      b = await _window(bob, rb);
      await _until(() => a!.contacts.isNotEmpty && b!.contacts.isNotEmpty, what: 'contacts');
      final bobOnA = a.contacts.single.linkId;
      final call = await _call(ca, cb, a, b, bobOnA);

      expect(a.canAskRecording, isTrue);
      await a.askRecording();
      await _until(() => b!.recordQuestion != null, what: "the question on Bob's side");
      expect(ra.log, isEmpty, reason: 'nothing records before everyone agreed');
      await b.answerRecording(true);
      await _until(() => ra.log.contains('start') && rb.log.contains('start'), what: 'both record');
      expect(a.liveRecording!.phase, RecordPhase.recording);
      expect(b.liveRecording!.phase, RecordPhase.recording);

      await b.stopRecording();
      await _until(() => ra.log.contains('stop') && rb.log.contains('stop'), what: 'both stop');
      await ca.callHangup(call, 'ended');
      a.activeCall = null;
      b.activeCall = null;
      await _until(() => a!.recordChoice != null && b!.recordChoice != null, what: 'the choice on both sides');
      await a.decideRecording(call, send: true);
      await b.decideRecording(call, send: true);
      await _until(() => (a!.recordingsByCall[call]?.complete ?? false) && (b!.recordingsByCall[call]?.complete ?? false),
          timeout: const Duration(seconds: 90), what: 'both have both recordings');
      expect(await File('${ra.dir}/theirs/video.mov').readAsBytes(), rb.track, reason: "Bob's track at Alice's");
      expect(await File('${rb.dir}/theirs/video.mov').readAsBytes(), ra.track, reason: "Alice's track at Bob's");

      // A second call: Bob says no, so nothing starts anywhere
      ra.log.clear();
      rb.log.clear();
      final call2 = await _call(ca, cb, a, b, bobOnA);
      await a.askRecording();
      await _until(() => b!.recordQuestion != null, what: 'the second question');
      await b.answerRecording(false);
      await _until(() => a!.recordingsByCall[call2]?.phase == RecordPhase.declined, what: 'declined at Alice');
      expect(a.recordingsByCall[call2]!.reason, 'contact_declined');
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(ra.log, isEmpty);
      expect(rb.log, isEmpty);
      expect(Directory('${alice.dir}/recordings/$call2').existsSync(), isFalse);
      await ca.callHangup(call2, 'ended');
    } finally {
      a?.dispose();
      b?.dispose();
      await Future.wait([alice.stop(), bob.stop()]);
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
