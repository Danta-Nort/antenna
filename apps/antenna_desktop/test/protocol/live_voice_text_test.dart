// SPDX-License-Identifier: AGPL-3.0-only
// A voice message's words between two windows on real antennad (D-223, experimental, PROTOCOL §27.5): Alice's window
// sends a recorded voice message with what the phone heard (`sendVoice` with a transcript: the file, then `file_media`
// through the core gate); Bob's window gets the length, the waveform and the words in the file's record, with their
// language. Then words in which the secret scanner finds a key never leave Alice: Bob's window gets the length and the
// waveform and no words.
// Run: ANTENNAD_BIN=<path to antennad> flutter test --tags live test/protocol/live_voice_text_test.dart
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/voice_notes.dart' show VoiceTranscript;
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/events.dart';
import '../support/xd_harness.dart';

// ignore_for_file: avoid_print

Future<void> until(bool Function() cond, {Duration timeout = const Duration(seconds: 60), String what = ''}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) throw TimeoutException('timeout: $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

Future<void> _pair(XControlClient a, XdNode alice, XControlClient b, XdNode bob) async {
  final inv = Events(a.open(InviteRequest(trust: 3, ttlSecs: 120, label: 'bob', password: alice.password)));
  final created = await inv.next<InviteCreated>();
  final join = Events(b.open(
      JoinRequest(link: created.link, trust: 3, label: 'alice', connectTimeoutMs: 5000, password: bob.password)));
  final sas = await inv.next<SasEvent>();
  await join.next<NeedInput>((e) => e.isSasCode);
  join.dialog.input(SasCodeInput(sas.code));
  await inv.next<NeedInput>((e) => e.isConfirm);
  inv.dialog.input(ConfirmInput(true, code: sas.code));
  await join.dialog.result;
}

/// The recorder's fixture (crates/antenna-files/tests/corpus/media), copied under a recorder's name.
String voiceAt(Directory root, String name) {
  final src = File('${Directory.current.path}/../../crates/antenna-files/tests/corpus/media/voice.m4a');
  return (File('${root.path}/$name')..writeAsBytesSync(src.readAsBytesSync())).path;
}

void main() {
  final antennad = findXd();

  test('a voice message\'s words reach the other window; words with a secret never leave', () async {
    final root = await tempRoot();
    final alice = XdNode('alice', root, antennad!);
    final bob = XdNode('bob', root, antennad);
    await Future.wait([alice.start(), bob.start()]);
    final a = XControlClient(alice.socket);
    final b = XControlClient(bob.socket);
    final ma = AppModel(connector: XControlClient.new, socketPath: alice.socket, factsEvery: const Duration(seconds: 1))
      ..phone = true;
    final mb = AppModel(connector: XControlClient.new, socketPath: bob.socket, factsEvery: const Duration(seconds: 1))
      ..phone = true;
    try {
      await a.init(alice.password);
      await b.init(bob.password);
      await openOwnerSession(a, alice.password);
      await openOwnerSession(b, bob.password);
      await _pair(a, alice, b, bob);
      for (final (m, pw) in [(ma, alice.password), (mb, bob.password)]) {
        await m.connect();
        expect(await m.login(pw), isNull);
      }
      await until(() => ma.contacts.isNotEmpty && ma.subscribed && mb.contacts.isNotEmpty && mb.subscribed,
          what: 'both windows see the contact');
      final link = ma.contacts.single.linkId;
      final wave = [for (var i = 0; i < 48; i++) (i * 53) % 256];

      // The words go with the voice message
      const words = 'Meet me at the station at six';
      await ma.sendVoice(link, voiceAt(root, 'voice-20261205-180000.m4a'),
          durationMs: 2090, waveform: wave, transcript: const VoiceTranscript(text: words, lang: 'en-US'));
      final id = ma.files.values.where((f) => !f.incoming && f.name == 'voice-20261205-180000.m4a').single.id;
      await until(() => mb.files[id]?.media?.transcript != null, what: 'bob: the words of the voice message');
      final got = mb.files[id]!.media!;
      expect((got.transcript!.text, got.transcript!.lang), (words, 'en-US'));
      expect(got.durationMs, 2090, reason: 'the length came with the words');
      expect(got.waveform, wave, reason: 'the waveform came with the words');

      // Words with a key in them: the voice message is described, its words stay behind
      const secret = 'the key is AKIAIOSFODNN7EXAMPLE';
      await ma.sendVoice(link, voiceAt(root, 'voice-20261205-180100.m4a'),
          durationMs: 2090, waveform: wave, transcript: const VoiceTranscript(text: secret, lang: 'en-US'));
      final id2 = ma.files.values.where((f) => !f.incoming && f.name == 'voice-20261205-180100.m4a').single.id;
      await until(() => mb.files[id2]?.media?.waveform != null, what: 'bob: the second voice message described');
      // The description and its words travel in one frame: once the waveform is here, no words will follow
      expect(mb.files[id2]!.media!.transcript, isNull, reason: 'the scanner kept the words on Alice\'s side');
      expect(mb.files[id2]!.media!.waveform, wave);
      print('VOICE TEXT: words shown on the other side; words with a key withheld');
    } on TimeoutException {
      print('ALICE LOG:\n${alice.log}\nBOB LOG:\n${bob.log}');
      rethrow;
    } finally {
      ma.dispose();
      mb.dispose();
      await Future.wait([alice.stop(), bob.stop()]);
      await root.delete(recursive: true);
    }
  }, skip: antennad == null ? 'needs antennad' : false, timeout: const Timeout(Duration(minutes: 3)));
}
