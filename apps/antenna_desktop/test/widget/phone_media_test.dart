// SPDX-License-Identifier: AGPL-3.0-only
// Photos and videos from the phone in original quality (D-159): the picked file goes through the send review (T-29) as
// it is (a HEIC stays a
// HEIC, a MOV a MOV) and Send hands the daemon that very file; Settings → "Send photos and videos: Original / Smaller"
// is Original by default and remembered; the composer's quiet "Original" switch sends a smaller copy for one send
// only and then goes back to the setting; a copy that cannot be made sends nothing and says why; computers show no
// switch.

import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/smaller_media.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/phone/media_chooser.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/send/send_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final class _FakePlatform implements PhonePlatform {
  String? picked;

  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');

  @override
  Future<bool> canScanQr() async => false;

  @override
  Future<String?> scanQr({String prompt = ''}) async => null;

  @override
  Future<String?> pickMedia() async => picked;
}

/// Makes "smaller copies" next to the original (`<name>.small.jpg`) and records what it was asked for.
final class _FakeSmaller implements SmallerMedia {
  _FakeSmaller(this.dir);
  final Directory dir;
  final made = <String>[];
  final discarded = <String>[];
  bool fail = false;

  /// The copy comes out larger than the original.
  bool grow = false;

  @override
  Future<String> smallerCopy(String path) async {
    if (fail) throw const SmallerMediaException('no encoder');
    final out = '${dir.path}/${path.split('/').last}.small.jpg';
    File(out).writeAsBytesSync(grow ? List.filled(4096, 0) : const [0xff, 0xd8, 0xff, 0xd9]);
    made.add(path);
    return out;
  }

  @override
  Future<void> discard(String copy) async => discarded.add(copy);
}

const _phone = Size(390, 844);
final en = l10nFor('en');

Future<AppModel> _model(FakeDaemon d) async {
  // The phone app (the composer's per-send switch is the computer's only)
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return m;
}

Future<void> _app(WidgetTester t, AppModel m, Appearance look, _FakePlatform platform) async {
  t.view.physicalSize = _phone;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: platform)));
  await t.pump(const Duration(milliseconds: 300));
}

/// The attach button with real file work (the staging copy) outside the fake clock.
Future<void> _attach(WidgetTester t) async {
  await t.runAsync(() async {
    await t.tap(find.byKey(const Key('attach')));
    await Future<void>.delayed(const Duration(milliseconds: 300));
  });
  await t.pump(const Duration(milliseconds: 300));
  // The send review slides up over the chat
  await t.pumpAndSettle();
}

/// What the send review shows, in order (T-29: every pick on the phone opens it; nothing waits in the composer).
List<String> _reviewed(WidgetTester t, AppModel m) {
  expect(m.stagedOf(emily.linkId), isEmpty, reason: 'nothing waits in the composer');
  return [for (final i in t.widget<SendReviewPage>(find.byType(SendReviewPage)).review.items) i.name];
}

/// The send review's Send.
Future<void> _send(WidgetTester t) async {
  await t.runAsync(() async {
    await t.tap(find.byKey(const Key('review-send')));
    await Future<void>.delayed(const Duration(milliseconds: 300));
  });
  await t.pump(const Duration(milliseconds: 300));
}

void main() {
  late Directory dir;
  late _FakePlatform platform;
  late _FakeSmaller smaller;
  late File heic;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-phone-media-');
    heic = File('${dir.path}/IMG_0001.HEIC')
      ..writeAsBytesSync(const [0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63]);
    platform = _FakePlatform()..picked = heic.path;
    smaller = _FakeSmaller(dir);
    final chooser = FileChooser.instance;
    final before = SmallerMedia.instance;
    FileChooser.instance = PhoneMediaChooser(platform);
    SmallerMedia.instance = smaller;
    addTearDown(() {
      FileChooser.instance = chooser;
      SmallerMedia.instance = before;
      dir.deleteSync(recursive: true);
    });
  });

  testWidgets('several photos picked at once are in the send review in the order picked, and Send sends them all (T-22)',
      (t) async {
    final second = File('${dir.path}/IMG_0002.PNG')
      ..writeAsBytesSync(const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    final third = File('${dir.path}/IMG_0003.HEIC')..writeAsBytesSync(heic.readAsBytesSync());
    var asked = 0;
    FileChooser.instance = PhoneMediaChooser(platform, many: () async {
      asked++;
      return [third.path, heic.path, second.path];
    });
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    await _app(t, m, Appearance(), platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    await _attach(t);

    expect(asked, 1, reason: 'one picker for all of them');
    expect(_reviewed(t, m), ['IMG_0003.HEIC', 'IMG_0001.HEIC', 'IMG_0002.PNG']);
    await _send(t);
    expect([for (final p in d.shared) p.split('/').last], ['IMG_0003.HEIC', 'IMG_0001.HEIC', 'IMG_0002.PNG']);
    expect(m.stagedOf(emily.linkId), isEmpty);
  });

  testWidgets('an app built before the several-photo picker still picks one', (t) async {
    FileChooser.instance =
        PhoneMediaChooser(platform, many: () => Future<List<String>>.error(MissingPluginException()));
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    await _app(t, m, Appearance(), platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    await _attach(t);
    expect(_reviewed(t, m), ['IMG_0001.HEIC']);
  });

  testWidgets('a picked HEIC photo is staged and sent as it is: the original by default', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    await _app(t, m, Appearance(), platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    await _attach(t);

    expect(_reviewed(t, m), ['IMG_0001.HEIC'], reason: 'the name and type the camera gave');
    // Originals are the default and the phone has no per-send switch (owner, 2026-12-01)
    expect(find.byKey(const Key('composer-original')), findsNothing);
    expect(find.text(en.composerOriginal), findsNothing);

    await _send(t);
    expect(d.shared, hasLength(1));
    expect(d.shared.single.split('/').last, 'IMG_0001.HEIC');
    expect(d.sharedContent[d.shared.single], heic.readAsBytesSync(), reason: 'the very bytes, not a conversion');
    expect(smaller.made, isEmpty);
  });

  testWidgets('the setting off sends smaller copies, with no switch in the composer', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    m.mediaOriginalDefault = false;
    await _app(t, m, Appearance(), platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    await _attach(t);
    expect(find.byKey(const Key('composer-original')), findsNothing);
    await _send(t);
    expect(smaller.made, hasLength(1));
    expect(d.shared.single, endsWith('IMG_0001.HEIC.small.jpg'));
    expect(smaller.discarded, [d.shared.single], reason: 'the copy is deleted once the daemon has it');
  });

  testWidgets('Settings: "Send photos in original" is on by default; off is remembered and sends smaller copies',
      (t) async {
    final store = AppearanceStore('${dir.path}/window.json');
    final look = Appearance.load(store);
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    await _app(t, m, look, platform);
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await t.pump(const Duration(milliseconds: 300));
    await openSettingsCategory(t, 'chats');
    final sw = find.byKey(const Key('phone-media-original-switch'));
    await t.scrollUntilVisible(sw, 200, scrollable: find.byType(Scrollable).first);
    expect(t.widget<Switch>(sw).value, isTrue);
    expect(find.text(en.phoneMediaOriginalSwitch), findsOneWidget);

    await t.tap(sw);
    await t.pump();
    expect(t.widget<Switch>(sw).value, isFalse);
    expect(look.sendMediaOriginal, isFalse);
    expect(m.mediaOriginalDefault, isFalse);
    expect(Appearance.load(store).sendMediaOriginal, isFalse, reason: 'kept in the settings file');
  });

  testWidgets('a "smaller" copy that came out larger is dropped and the original goes', (t) async {
    smaller.grow = true;
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    await _app(t, m, Appearance(), platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    m.mediaOriginalDefault = false;
    await _attach(t);
    await _send(t);
    expect(smaller.made, hasLength(1));
    expect(d.shared.single.split('/').last, 'IMG_0001.HEIC');
    expect(smaller.discarded, hasLength(1));
  });

  testWidgets('a smaller copy that cannot be made sends nothing and says why', (t) async {
    smaller.fail = true;
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    await _app(t, m, Appearance(), platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    m.mediaOriginalDefault = false;
    await _attach(t);
    await _send(t);
    expect(d.shared, isEmpty);
    // The photo is in the chat since Send (T-26), with why it did not go on its tile
    final a = m.sendingIn(emily.linkId).going.single;
    expect(a.error, isA<SmallerMediaException>());
    expect(find.textContaining(en.filesErrSmaller), findsOneWidget);
  });

  testWidgets('no switch without a platform that makes smaller copies, or for other files', (t) async {
    SmallerMedia.instance = null;
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    await _app(t, m, Appearance(), platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    await _attach(t);
    expect(_reviewed(t, m), hasLength(1));
    expect(find.byKey(const Key('composer-original')), findsNothing);

    SmallerMedia.instance = smaller;
    await t.tap(find.byKey(const Key('review-close')));
    await t.pumpAndSettle();
    platform.picked = (File('${dir.path}/notes.pdf')..writeAsBytesSync(const [0x25, 0x50, 0x44, 0x46])).path;
    await _attach(t);
    expect(_reviewed(t, m), ['notes.pdf']);
    expect(find.byKey(const Key('composer-original')), findsNothing);
  });
}
