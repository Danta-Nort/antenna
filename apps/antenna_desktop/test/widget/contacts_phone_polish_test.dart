// SPDX-License-Identifier: AGPL-3.0-only
// The contacts screens as a first-time person meets them on an iPhone (390×844), in Russian where Russian words are
// the longer ones: an `@` typed or pasted in front of a name is not doubled; "Codes differ" and what a scan found come
// into view; a request's line wraps rather than cutting off, and a request without a name gets a neutral picture; the
// link lifetime chips fit a window as narrow as a phone; the owner prompt of a phone's release build shows no command
// line.

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/widgets/dev_text.dart';
import 'package:antenna_desktop/ui/widgets/experimental_tag.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_contacts.dart';
import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

const _iphone = Size(390, 844);

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

final class _Scanner implements QrScanner {
  String? next;
  @override
  Future<bool> available() async => true;
  @override
  Future<String?> scan({String prompt = ''}) async => next;
}

Future<(AppModel, FakeDaemon)> _model({void Function(FakeDaemon d)? setup}) async {
  final d = FakeDaemon(contacts: [emily], history: demoHistory())..protoVersion = contactsVersion;
  setup?.call(d);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  await m.refreshRequests();
  return (m, d);
}

Future<void> _phone(WidgetTester t, AppModel m, {LangChoice lang = LangChoice.system}) async {
  t.view.physicalSize = _iphone;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: Appearance(lang: lang), home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _tap(WidgetTester t, String key) async {
  final f = find.byKey(Key(key));
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

/// [f] is on the phone's screen, not below the fold.
void _onScreen(WidgetTester t, Finder f) {
  final r = t.getRect(f);
  expect(r.top, greaterThanOrEqualTo(0));
  expect(r.bottom, lessThanOrEqualTo(_iphone.height), reason: 'below the fold');
}

void main() {
  late _Scanner scanner;
  setUp(() => QrScanner.instance = scanner = _Scanner());
  tearDown(() {
    QrScanner.instance = null;
    releaseBuild = false;
  });

  testWidgets('adding by @name carries no "experimental" tag', (t) async {
    final (m, _) = await _model();
    await _phone(t, m);
    await _tap(t, 'phone-add-contact');
    expect(find.byKey(const Key('add-username-field')), findsOneWidget);
    expect(find.byType(ExperimentalTag), findsNothing);
  });

  testWidgets('an @ typed or pasted in front of a name is not doubled; the name still goes as typed', (t) async {
    final (m, d) = await _model(setup: (d) => d.directory['leo_park'] = 'Leo Park');
    await _phone(t, m);
    await _tap(t, 'phone-add-contact');
    await t.enterText(find.byKey(const Key('add-username-field')), '@leo_park');
    await t.pump();
    expect(t.widget<TextField>(find.byKey(const Key('add-username-field'))).controller!.text, 'leo_park');
    expect(find.text(en.addContactByNameHint), findsOneWidget, reason: 'a good name, no rule broken');
    await t.enterText(find.byKey(const Key('add-username-field')), ' @@Leo_Park');
    await t.pump();
    expect(t.widget<TextField>(find.byKey(const Key('add-username-field'))).controller!.text, 'Leo_Park',
        reason: 'the case stays as typed');
    // An @ inside a name is still the person's typo, said by the rules.
    await t.enterText(find.byKey(const Key('add-username-field')), 'leo@park');
    await t.pump();
    expect(find.text(en.usernameBadCharacter), findsOneWidget);

    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    await _tap(t, 'phone-tab-settings');
    await openSettingsCategory(t, 'profile');
    await _tap(t, 'settings-username');
    await t.enterText(find.byKey(const Key('username-field')), '@Mia_Chen');
    await t.pump();
    expect(t.widget<TextField>(find.byKey(const Key('username-field'))).controller!.text, 'Mia_Chen');
    await _tap(t, 'username-save');
    expect(d.username.name, 'Mia_Chen');
  });

  testWidgets('Verify: "Codes differ" and a scan that is not a code come into view on a phone', (t) async {
    late ContactInfo leo;
    final (m, _) = await _model(setup: (d) {
      leo = d.v9Contact('Leo Park', 60);
      d
        ..contactList = [leo]
        ..verifyCodes[leo.linkId] = const VerifyCodeReply(sas: '492051', qr: 'antenna://verify#QQQQ');
    });
    await _phone(t, m, lang: LangChoice.ru);
    await _tap(t, 'contact-Leo Park');
    // Verification is on the contact's page (the phone's chat bar has the name and the calls only)
    await _tap(t, 'chat-header-name');
    await _tap(t, 'card-verify');
    // The person taps the button where it is, without scrolling first.
    final differ = find.byKey(const Key('verify-differ'));
    expect(t.getRect(differ).bottom, lessThanOrEqualTo(_iphone.height), reason: 'the button is on screen');
    await t.tap(differ);
    await t.pumpAndSettle();
    _onScreen(t, find.byKey(const Key('verify-differ-help')));

    scanner.next = 'https://example.com/not-a-code';
    await _tap(t, 'verify-scan');
    _onScreen(t, find.byKey(const Key('verify-error')));
    expect(find.text(ru.verifyScanNotCode), findsOneWidget);
  });

  testWidgets('requests: the line wraps instead of cutting off; a request without a name has a neutral picture',
      (t) async {
    final now = fixedNow.millisecondsSinceEpoch;
    final (m, _) = await _model(setup: (d) => d.pendingRequests.addAll([
          FakeRequest(
              RequestInfo(id: 'r1', name: 'Leo Park', username: 'leo_park', via: ContactVia.username, createdMs: now,
                  messages: 2),
              const []),
          FakeRequest(RequestInfo(id: 'r2', name: '', via: ContactVia.link, createdMs: now, messages: 0), const []),
        ]));
    await _phone(t, m, lang: LangChoice.ru);
    await _tap(t, 'requests-entry');
    final line = find.textContaining(ru.requestViaUsername);
    expect(line, findsOneWidget);
    expect(t.renderObject<RenderParagraph>(line).didExceedMaxLines, isFalse, reason: 'nothing cut off');
    // "Someone" is a word, not a name: no initials made of it.
    final noName = find.byKey(const Key('request-r2'));
    expect(find.descendant(of: noName, matching: find.text(ru.requestNoName)), findsOneWidget);
    expect(find.descendant(of: noName, matching: find.text('?')), findsOneWidget);
    // The initials "Someone" would give in Russian (Cyrillic written with escapes: it belongs only in the localization).
    expect(find.descendant(of: noName, matching: find.text('\u041a\u0422')), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('"Add with a code" fits a narrow window in Russian: the link lifetime chips wrap', (t) async {
    final (m, _) = await _model();
    // The phone has no "Add with a code"; a computer's window as narrow as a phone still has it.
    m.phone = false;
    await _phone(t, m, lang: LangChoice.ru);
    await _tap(t, 'phone-add-contact');
    await _tap(t, 'add-with-code');
    expect(t.takeException(), isNull, reason: 'no overflow at 390 points');
    for (final label in [ru.pairTtl5m, ru.pairTtl10m, ru.pairTtl1h, ru.pairTtl24h]) {
      final chip = find.text(label);
      await t.ensureVisible(chip);
      await t.pumpAndSettle();
      expect(t.getRect(chip).right, lessThanOrEqualTo(_iphone.width), reason: label);
    }
  });

  testWidgets("the owner prompt of a phone's release build shows no command line; a debug build keeps it",
      (t) async {
    for (final release in [true, false]) {
      releaseBuild = release;
      final (m, _) = await _model(setup: (d) => d.directory['leo_park'] = 'Leo Park');
      await _phone(t, m);
      await _tap(t, 'phone-add-contact');
      await t.enterText(find.byKey(const Key('add-username-field')), 'leo_park');
      await t.pump();
      await _tap(t, 'add-username-go');
      await _tap(t, 'found-message');
      expect(find.byKey(const Key('owner-password')), findsOneWidget);
      expect(find.text('antenna add @leo_park'), release ? findsNothing : findsOneWidget, reason: 'release: $release');
      await t.pumpWidget(const SizedBox());
    }
  });
}
