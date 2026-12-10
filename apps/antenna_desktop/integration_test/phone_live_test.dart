// SPDX-License-Identifier: AGPL-3.0-only
// The phone app live, the way a person uses it (docs/proposals/MOBILE.md §7 item 7): a fresh node is created at the
// gate, a computer's invite link is pasted under "Add a contact", the verification code the computer shows is typed in,
// a message goes out and its answer comes back, then a photo goes each way (D-158: the phone checks pictures in its own
// process and shows the picture it rebuilt), then the camera's HEIC photo and HEVC HDR video go each way in original
// quality and arrive bit-identical (D-159: the phone checks them by their containers), all through the app's own
// screens. The computer is a real
// `antennad` driven by `integration_test/live_peer.py`, which also gives this test the link, the code and a nonce.
//
// On an iPhone simulator the core is linked into the app (as in the shipped app) and the node on the other side is
// reached over the internet (`ios/live-sim.sh`). On an Android emulator the core is the APK's libantenna_mobile.so and
// the run's settings come from a file the driver pushes to the device (`android/live-emu.sh`, ANTENNA_LIVE_CONFIG),
// since the invite exists only after the APK is built; there the received photo and video are also shown with
// Android's own decoders (D-168). On Linux the same app runs with the core as a shared library and
// both nodes on the same computer, so the test also runs where there is no Mac:
//   python3 integration_test/live_peer.py --local
// Without the defines below the test is skipped.
@Tags(['live'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:antenna_desktop/host/embedded_host.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart' show ChannelSmallerMedia;
import 'package:antenna_desktop/host/sent_previews.dart';
import 'package:antenna_desktop/host/smaller_media.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/phone/main_phone.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart' show AppModel, ChatEntry;
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/voice.dart' show isVoiceNote;
import 'package:antenna_desktop/theme/tokens.dart' show XColors;
import 'package:antenna_desktop/ui/chat/composer.dart' show PhoneComposerExtras;
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/groups/media_many.dart' show MediaManyPicker;
import 'package:antenna_desktop/ui/pairing/join_dialog.dart';
import 'package:antenna_desktop/ui/pairing/pairing_widgets.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart' show DeliveryMark;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

part 'phone_live_smoke.dart';

/// A JSON file on the device with `invite`, `code_file`, `nonce` and `media` (Android: written by the driver after the
/// build); its values take the place of the defines below.
const _configFile = String.fromEnvironment('ANTENNA_LIVE_CONFIG');

Map<String, Object?> _readConfig() {
  if (_configFile.isEmpty) return const {};
  try {
    final j = jsonDecode(File(_configFile).readAsStringSync());
    return j is Map<String, Object?> ? j : const {};
  } on Object {
    return const {};
  }
}

final _config = _readConfig();

String _setting(String key, String define) => _config[key] is String ? _config[key]! as String : define;

/// The computer's invite link.
final _invite = _setting('invite', const String.fromEnvironment('ANTENNA_LIVE_INVITE'));

/// Where the driver puts the computer's verification code once the phone has connected (the code exists only then).
final _codeFile = _setting('code_file', const String.fromEnvironment('ANTENNA_LIVE_CODE_FILE'));

/// Marks this run's messages, so an answer from an earlier run never passes for this one.
final _nonce = _setting('nonce', const String.fromEnvironment('ANTENNA_LIVE_NONCE'));


/// The release smoke of the conversation's look (`phone_live_smoke.dart`): set by live_peer.py --mac and --local.
const _smoke = bool.fromEnvironment('ANTENNA_LIVE_SMOKE');

/// The interface's language: `ru` or English.
const _lang = String.fromEnvironment('ANTENNA_LIVE_LANG');

/// The core as a shared library (Linux; on Android the APK's); on iOS it is linked into the app.
final _lib = Platform.isAndroid ? 'libantenna_mobile.so' : const String.fromEnvironment('ANTENNA_MOBILE_LIB');

/// The camera's photo and video (`crates/antenna-files/tests/corpus/media`), the same files the driver sends.
final _media = _setting('media', const String.fromEnvironment('ANTENNA_LIVE_MEDIA'));

/// The fixtures under the names the phone sends them with (the driver looks for them) and the names the computer
/// sends them back with.
const _mediaFiles = [('photo.heic', 'IMG', 'HEIC'), ('video-hdr.mov', 'IMG', 'MOV')];

/// The name the phone gives the computer, and the one `live_peer.py` gives the phone.
const _peerLabel = 'server';
const _password = 'password-of-the-phone-123';

/// A 32 × 24 PNG the phone sends as its photo (the system's picker is not driven by the test).
const _photo =
    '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'
    'TkSuQmCC';

/// The photo picker as the test drives it: the file the test wrote.
final class _Picked implements FileChooser {
  const _Picked(this.path);
  final String path;

  @override
  Future<String?> pick(String confirm) async => path;
}

Future<void> _until(WidgetTester t, bool Function() cond, String what,
    {Duration timeout = const Duration(seconds: 120)}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > timeout) {
      // What the screen shows, for the log: an error line in a form says more than the timeout.
      final shown = [
        for (final e in find.byType(Text).hitTestable().evaluate())
          if ((e.widget as Text).data case final d? when d.trim().isNotEmpty) d,
      ];
      _say('on screen: ${shown.join(' | ')}');
      if (_shots && !_failed) {
        _failed = true;
        await _shot(t, 'failed');
      }
      fail('timeout: $what');
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await t.pump();
  }
}

Future<void> _tap(WidgetTester t, Finder f) async {
  // A button that follows what was just typed (Send replaces the microphone) comes with the next frames.
  await _until(t, () => f.evaluate().isNotEmpty, f.describeMatch(Plurality.one),
      timeout: const Duration(seconds: 20));
  await t.ensureVisible(f);
  await t.pump();
  // A widget is found as soon as a sheet starts sliding in, still below the screen's edge; a tap then lands outside
  // it. Wait until a tap at its center reaches it (the simulator's frames come slower than on Linux).
  await _until(t, () => f.hitTestable().evaluate().isNotEmpty, 'a tappable ${f.describeMatch(Plurality.one)}',
      timeout: const Duration(seconds: 20));
  await t.tap(f);
  await t.pump();
}

Future<void> _type(WidgetTester t, Finder f, String text) async {
  await t.ensureVisible(f);
  await t.enterText(f, text);
  await t.pump();
}

/// The driver's line on stdout (the simulator's output comes back through `flutter test`).
void _say(String what) => debugPrint('ANTENNA_LIVE: $what');

/// The send review that every attach opens on a phone (T-29): wait for it, then its Send.
Future<void> _sendReviewed(WidgetTester t, String what) async {
  await _until(t, () => find.byKey(const Key('review-send')).evaluate().isNotEmpty, '$what in the send review');
  await _tap(t, find.byKey(const Key('review-send')));
  await _until(t, () => find.byKey(const Key('review')).evaluate().isEmpty, 'the send review closed');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final skip = _invite.isEmpty || _codeFile.isEmpty || _nonce.isEmpty || _media.isEmpty
      ? 'run through integration_test/live_peer.py (needs ANTENNA_LIVE_INVITE, _CODE_FILE, _NONCE and _MEDIA)'
      : !Platform.isIOS && !Platform.isAndroid && _lib.isEmpty
          ? 'off iOS the core comes as a shared library: ANTENNA_MOBILE_LIB'
          : null;

  testWidgets('a new phone joins a computer\'s invite, checks the code, and messages go both ways', (t) async {
    // A fresh node every run, in the app's own temporary folder: never the app's real data.
    final root = Directory.systemTemp.createTempSync('antenna-live-');
    final core = EmbeddedCore.bind(Platform.isIOS ? DynamicLibrary.process() : DynamicLibrary.open(_lib));
    final host = EmbeddedHost(
      core,
      dataDir: '${root.path}/core',
      linksDir: '${root.path}/links',
      // Through the relay on Linux too: a link invite needs one (the joiner waits on the relay until it is added).
      relay: 'n0',
    );
    // No Face ID here: the password is the owner's proof, as on a phone without biometry.
    // What the app's own start (`main_phone.dart` main) wires on an iPhone besides the core, in this run's folder: the
    // phone's media decoders, the composer's and the sent photos' copies, and voice messages. Without them a sent
    // photo has no preview copy (a placeholder tile) and a voice message is a file row, which the person never sees.
    if (Platform.isIOS) {
      SmallerMedia.instance = const ChannelSmallerMedia();
      MediaShow.instance = const ChannelMediaShow(phone: true);
      OutgoingStaging.instance = OutgoingStaging('${root.path}/outgoing');
      SentPreviews.instance = SentPreviews.forPhone(root.path);
      final voice = ChannelVoiceNotes();
      VoiceNotes.instance = voice;
      VoiceFolder.instance = VoiceFolder('${root.path}/voice');
      PhoneComposerExtras.voice = voice;
    }
    final model = await startPhoneCore(host);
    try {
      // The owner's dark theme; Russian when the run asks for it (ANTENNA_LIVE_LANG=ru), as his phone shows it.
      await t.pumpWidget(phoneApp(model,
          appearance: Appearance(initial: ThemeChoice.dark, lang: _lang == 'ru' ? LangChoice.ru : LangChoice.en)));
      unawaited(model.connect());

      // The gate: create the node.
      // A phone's first launch (D-170): the welcome offers a PIN; the test keeps a password (no PIN pad to drive),
      // then passes the Face ID offer and the profile step when they come.
      await _until(
          t,
          () =>
              find.byKey(const Key('setup-use-password')).evaluate().isNotEmpty ||
              find.byKey(const Key('password2')).evaluate().isNotEmpty,
          'the gate offers a new node');
      if (find.byKey(const Key('password2')).evaluate().isEmpty) {
        await _tap(t, find.byKey(const Key('setup-use-password')));
        await _until(t, () => find.byKey(const Key('password2')).evaluate().isNotEmpty, 'the password form');
      }
      await _type(t, find.byKey(const Key('password')), _password);
      await _type(t, find.byKey(const Key('password2')), _password);
      await _tap(t, find.byKey(const Key('submit')));
      await _until(
          t,
          () =>
              find.byKey(const Key('phone-add-contact')).evaluate().isNotEmpty ||
              find.byKey(const Key('setup-faceid-later')).evaluate().isNotEmpty ||
              find.byKey(const Key('profile-setup-done')).evaluate().isNotEmpty,
          'past the password',
          timeout: const Duration(minutes: 3));
      if (find.byKey(const Key('setup-faceid-later')).evaluate().isNotEmpty) {
        await _tap(t, find.byKey(const Key('setup-faceid-later')));
        await _until(t, () => find.byKey(const Key('profile-setup-done')).evaluate().isNotEmpty, 'the profile step');
      }
      if (find.byKey(const Key('profile-setup-done')).evaluate().isNotEmpty) {
        await _type(t, find.byKey(const Key('profile-name')), 'Phone');
        await _tap(t, find.byKey(const Key('profile-setup-done')));
      }
      await _until(t, () => find.byKey(const Key('phone-add-contact')).evaluate().isNotEmpty, 'the chats tab',
          timeout: const Duration(minutes: 3));
      _say('node created');

      // Add a contact → paste the link.
      await _tap(t, find.byKey(const Key('phone-add-contact')));
      // "Add contact" is a page when the core adds by @name, QR or link (D-171), the old sheet otherwise; pasting with
      // nothing on the clipboard opens the join form empty.
      await _until(
          t,
          () =>
              find.byKey(const Key('add-paste-link')).evaluate().isNotEmpty ||
              find.byKey(const Key('phone-paste-link')).evaluate().isNotEmpty,
          'the add page');
      final page = find.byKey(const Key('add-paste-link')).evaluate().isNotEmpty;
      await _tap(t, find.byKey(Key(page ? 'add-paste-link' : 'phone-paste-link')));
      await _until(t, () => find.byKey(const Key('join-link')).evaluate().isNotEmpty, 'the join form');
      await _type(t, find.byKey(const Key('join-link')), _invite);
      await _type(t, find.byKey(const Key('join-label')), _peerLabel);
      // The phone's form asks no level (it adds at Normal, as a person does); a computer's form has the grid.
      if (find.byKey(const Key('trust-3')).evaluate().isNotEmpty) await _tap(t, find.byKey(const Key('trust-3')));
      if (find.byKey(const Key('owner-password')).evaluate().isNotEmpty) {
        await _type(t, find.byKey(const Key('owner-password')), _password);
      }
      await _tap(t, find.byKey(const Key('join-start')));

      // Connected: a link adds the computer at once, its code compared later in the chat (the phone's one short
      // step); an app that still asks for the code the computer shows gets it from the driver, which reads it from
      // the computer's node only now (it is derived from this handshake), as a person reads it off the screen.
      await _until(
          t,
          () =>
              find.byKey(const Key('sas-input')).evaluate().isNotEmpty ||
              find.byType(LinkedSummary).evaluate().isNotEmpty,
          'the code entry or linked',
          timeout: const Duration(minutes: 3));
      if (find.byKey(const Key('sas-input')).evaluate().isNotEmpty) {
        _say('code asked');
        final code = await _readCode(t);
        expect(code, matches(RegExp(r'^\d{6}$')));
        await _type(t, find.byKey(const Key('sas-input')), code);
        await _tap(t, find.byKey(const Key('sas-submit')));
      }

      // The computer checks the code and its owner confirms: linked.
      await _until(t, () => find.byType(LinkedSummary).evaluate().isNotEmpty, 'linked',
          timeout: const Duration(minutes: 3));
      _say('linked');
      expect(model.contacts.map((c) => c.label), contains(_peerLabel));
      await _tap(t, find.descendant(of: find.byType(JoinDialog), matching: find.byType(FilledButton)));
      await _until(t, () => find.byType(JoinDialog).evaluate().isEmpty, 'the join dialog closed');

      // The chat: a message out, the answer back.
      // The phone opens the new contact's chat by itself after adding it; otherwise the chat list's row opens it (a
      // tap on the name in an open chat's header would open the contact's page instead).
      await _until(
          t,
          () =>
              find.byKey(const Key('composer')).evaluate().isNotEmpty || find.text(_peerLabel).evaluate().isNotEmpty,
          'the computer in the chat list or its chat');
      await Future<void>.delayed(const Duration(seconds: 1));
      await t.pump();
      if (find.byKey(const Key('composer')).evaluate().isEmpty) await _tap(t, find.text(_peerLabel).first);
      await _until(t, () => find.byKey(const Key('composer')).evaluate().isNotEmpty, 'the conversation');
      await _type(t, find.byKey(const Key('composer')), 'ping from the phone $_nonce');
      await _tap(t, find.byKey(const Key('send')));
      _say('sent');
      await _until(t, () => find.textContaining('pong $_nonce').evaluate().isNotEmpty, 'the computer\'s answer',
          timeout: const Duration(minutes: 3));
      _say('answer shown');
      if (_smoke) await _releaseSmoke(t, model, root);

      // A photo from the phone: the attach button, the photo in the send review (T-29), its Send.
      final photo = File('${root.path}/phone-$_nonce.png')..writeAsBytesSync(base64Decode(_photo));
      FileChooser.instance = _Picked(photo.path);
      await _tap(t, find.byKey(const Key('attach')));
      await _sendReviewed(t, 'the photo');
      await _until(t, () => model.files.values.any((f) => !f.incoming && f.name.contains(_nonce)), 'the photo sent',
          timeout: const Duration(minutes: 2));
      _say('photo sent');

      // A photo from the computer: checked in the phone's core and shown as the picture it rebuilt.
      bool computers(FileInfo f) => f.incoming && f.name.contains('computer-$_nonce');
      await _until(t, () => model.files.values.any(computers), 'the computer\'s photo offered',
          timeout: const Duration(minutes: 3));
      await _until(t, () {
        final f = model.files.values.where(computers).firstOrNull;
        return f != null && find.byKey(Key('chat-picture-img-${f.id.substring(0, 8)}')).evaluate().isNotEmpty;
      }, 'the computer\'s photo shown', timeout: const Duration(minutes: 3));
      final got = model.files.values.firstWhere(computers);
      _say('photo shown: state ${got.state}, verdict ${got.verdict}');

      // The camera's HEIC and HEVC video from the phone, as picked: the composer sends the file itself.
      for (final (file, prefix, ext) in _mediaFiles) {
        final name = '$prefix-$_nonce.$ext';
        final copy = File('${root.path}/$name')..writeAsBytesSync(File('$_media/$file').readAsBytesSync());
        FileChooser.instance = _Picked(copy.path);
        await _tap(t, find.byKey(const Key('attach')));
        await _sendReviewed(t, name);
        await _until(t, () => model.files.values.any((f) => !f.incoming && f.name == name), '$name sent',
            timeout: const Duration(minutes: 2));
        _say('$name sent');
      }

      // The same files from the computer: checked in the phone's core by their containers, accepted, and saved as
      // the very bytes that were sent.
      for (final (file, _, ext) in _mediaFiles) {
        final name = 'computer-$_nonce.${ext.toLowerCase()}';
        bool mine(FileInfo f) => f.incoming && f.name == name;
        await _until(t, () => model.files.values.where(mine).any((f) => f.state == 'checked' || f.state == 'accepted'),
            '$name checked', timeout: const Duration(minutes: 3));
        final f = model.files.values.firstWhere(mine);
        _say('$name: state ${f.state}, verdict ${f.verdict}, mime ${f.mime}');
        expect(f.verdict, isNot(anyOf('failed', 'threat')), reason: '$name: ${f.verdict}');
        if (f.state != 'accepted') {
          // The phone may accept it by itself meanwhile (media from a contact it saves): then "already accepted"
          final err = await model.acceptFile(f.id);
          if (err != null) {
            await _until(t, () => model.files[f.id]?.state == 'accepted', '$name accepted ($err)');
          }
        }
        await _until(t, () => model.files[f.id]?.savedPath != null, '$name saved');
        final saved = File(model.files[f.id]!.savedPath!).readAsBytesSync();
        final sent = File('$_media/$file').readAsBytesSync();
        expect(saved, sent, reason: '$name: bit-identical');
        _say('$name saved bit-identical: ${saved.length} bytes');
        if (Platform.isAndroid) {
          // Shown with the phone's own decoders (D-168): ImageDecoder for HEIC, the media retriever for HEVC.
          const show = ChannelMediaShow(phone: true);
          final path = model.files[f.id]!.savedPath!;
          // A camera's HDR video is HEVC Main 10: a phone with no decoder for that profile (older phones, the
          // emulator's software decoder) cannot draw its frame and must say so, not fail otherwise.
          final main10 =
              ext != 'MOV' || await const MethodChannel('antenna/media').invokeMethod<bool>('hevcMain10') == true;
          if (main10) {
            final r = ext == 'MOV' ? await show.video(path, maxPixels: 512) : await show.photo(path, maxPixels: 512);
            expect([r.width > 0, r.height > 0, r.bytes.isNotEmpty], [true, true, true], reason: name);
            _say('$name shown by Android: ${r.width}x${r.height}, ${r.durationMs ?? 0} ms, hdr ${r.hdr}');
          } else {
            await expectLater(show.video(path, maxPixels: 512),
                throwsA(isA<MediaShowException>().having((e) => e.reason, 'reason', MediaShowFailure.unsupported)),
                reason: name);
            _say('$name not shown: this device has no HEVC Main 10 decoder (unsupported, as expected)');
          }
        }
      }
      _say('done');
      expect(_problems, isEmpty, reason: 'the release smoke found what a person would see wrong');
    } finally {
      model.dispose();
      await host.stop();
      root.deleteSync(recursive: true);
    }
  }, skip: skip != null, timeout: const Timeout(Duration(minutes: 12)));
}

/// The code file, once the driver has written it.
Future<String> _readCode(WidgetTester t) async {
  final f = File(_codeFile);
  final sw = Stopwatch()..start();
  while (true) {
    if (f.existsSync()) {
      final s = f.readAsStringSync().trim();
      if (s.isNotEmpty) return s;
    }
    if (sw.elapsed > const Duration(minutes: 3)) fail('no code in $_codeFile');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await t.pump();
  }
}
