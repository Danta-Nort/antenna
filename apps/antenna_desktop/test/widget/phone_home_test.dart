// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's main screen (D-152): narrow, the list and a tapped chat on its own screen with Back; wide (iPhone
// Duo's inner screen, an iPad), side by side; folding and unfolding keep the open chat; "Add a contact" offers the
// scanner only where the camera can scan, and a scanned invite opens Join while anything else is refused. With the
// on-screen keyboard up on a short screen (iPhone Duo's outer screen, an iPhone SE), the empty list and the join form
// still fit and every field of the form can be scrolled to and tapped.

import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/home/contact_list.dart';
import 'package:antenna_desktop/ui/phone/media_chooser.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/search/search_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final class _FakePlatform implements PhonePlatform {
  _FakePlatform({this.canScan = true, this.scanned});
  final bool canScan;
  final String? scanned;
  int scans = 0;

  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');

  @override
  Future<bool> canScanQr() async => canScan;

  @override
  Future<String?> scanQr({String prompt = ''}) async {
    scans++;
    return scanned;
  }

  String? photo;
  int picks = 0;

  @override
  Future<String?> pickMedia() async {
    picks++;
    return photo;
  }
}

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

Future<void> _app(WidgetTester t, AppModel m, Size size, {PhonePlatform? platform}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: platform ?? _FakePlatform())));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _resize(WidgetTester t, Size size) async {
  t.view.physicalSize = size;
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
}

const _phone = Size(390, 844);
const _unfolded = Size(951, 669);

void main() {
  testWidgets('narrow: the list, then a tapped chat on its own screen, Back returns', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    await _app(t, m, _phone);
    expect(find.byType(ContactList), findsOneWidget);
    expect(find.byType(ChatView), findsNothing, reason: 'a phone shows the list alone');
    expect(find.byKey(const Key('phone-tab-chats')), findsOneWidget);
    expect(find.byKey(const Key('phone-tab-settings')), findsOneWidget);

    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsOneWidget);
    expect(find.byType(ChatView), findsOneWidget);
    expect(m.selectedLinkId, emily.linkId);

    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsNothing);
    expect(find.byType(ContactList), findsOneWidget);
  });

  testWidgets('wide: the list and the conversation side by side, no extra screen', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    await _app(t, m, _unfolded);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsNothing);
    expect(find.byType(ContactList), findsOneWidget);
    expect(find.byType(ChatView), findsOneWidget);
  });

  testWidgets('unfolding with a chat open moves it next to the list; folding keeps the chat selected', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    await _app(t, m, _phone);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsOneWidget);

    await _resize(t, _unfolded);
    await t.pumpAndSettle();
    expect(find.byType(PhoneChatPage), findsNothing, reason: 'the pushed screen gave way to the pane');
    expect(find.byType(ChatView), findsOneWidget);
    expect(m.selectedLinkId, emily.linkId, reason: 'the same chat is open');

    await _resize(t, _phone);
    await t.pumpAndSettle();
    expect(m.selectedLinkId, emily.linkId);
    expect(find.byType(ContactList), findsOneWidget);
  });

  testWidgets('the tab survives folding', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    await _app(t, m, _phone);
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('settings-privacy')), findsOneWidget);
    await _resize(t, _unfolded);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('settings-privacy')), findsOneWidget);
  });

  testWidgets('add a contact: the scanner where the camera can scan, a scanned invite opens Join', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    final p = _FakePlatform(scanned: 'x://pair#AAAAAAAAAAAA.BBBBBBBBBBBB.relay');
    await _app(t, m, _phone, platform: p);
    await t.tap(find.byKey(const Key('phone-add-contact')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('phone-scan-qr')), findsOneWidget);
    expect(find.byKey(const Key('phone-paste-link')), findsOneWidget);
    await t.tap(find.byKey(const Key('phone-scan-qr')));
    await t.pumpAndSettle();
    expect(p.scans, 1);
    // The join dialog opened with the scanned link in it.
    expect(find.textContaining('x://pair#AAAAAAAAAAAA.BBBBBBBBBBBB.relay', findRichText: true), findsWidgets);
  });

  testWidgets('add a contact: no scanner offered without one; a QR code that is not an invite is refused', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    await _app(t, m, _phone, platform: _FakePlatform(canScan: false));
    await t.tap(find.byKey(const Key('phone-add-contact')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('phone-scan-qr')), findsNothing);
    expect(find.byKey(const Key('phone-paste-link')), findsOneWidget);
    await t.tapAt(const Offset(10, 10));
    await t.pumpAndSettle();

    final p = _FakePlatform(scanned: 'https://example.com/not-an-invite');
    await _app(t, m, _phone, platform: p);
    await t.tap(find.byKey(const Key('phone-add-contact')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('phone-scan-qr')));
    await t.pumpAndSettle();
    expect(find.text('That QR code is not an Antenna invite.'), findsOneWidget);
  });

  // The on-screen keyboard over a short screen: the Scaffold below the dialog shrinks to what is left above it, and so
  // does the dialog. Sizes in logical pixels: iPhone Duo's outer screen (its 1398 × 2034 screenshots at 3x) and an
  // iPhone SE; the keyboard's height includes its suggestion bar.
  for (final (name, size, top, keyboard) in [
    ('iPhone Duo outer screen', const Size(466, 678), 59.0, 336.0),
    ('iPhone SE', const Size(375, 667), 20.0, 260.0),
  ]) {
    testWidgets('$name with the keyboard up: the empty list fits, every field of the join form can be tapped',
        (t) async {
      final m = await _model(FakeDaemon());
      t.view.padding = FakeViewPadding(top: top, bottom: 34);
      t.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await _app(t, m, size, platform: _FakePlatform(canScan: false));
      expect(find.byKey(const Key('phone-add-contact')), findsOneWidget);
      expect(t.takeException(), isNull, reason: 'the empty contact list under the keyboard');

      await t.tap(find.byKey(const Key('phone-add-contact')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('phone-paste-link')));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull, reason: 'the join form under the keyboard');

      // As a person scrolls the form to each field in turn; a tap at its center must reach it.
      for (final key in ['join-link', 'join-label', 'trust-3', 'owner-password', 'join-start']) {
        final f = find.byKey(Key(key));
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        expect(f.hitTestable(), findsOneWidget, reason: '$key is not tappable under the keyboard');
      }
      await t.ensureVisible(find.byKey(const Key('trust-3')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('trust-3')));
      await t.pumpAndSettle();
      expect(find.textContaining('antenna join', findRichText: true), findsOneWidget);
      expect(find.textContaining('--trust 3', findRichText: true), findsOneWidget);
    });
  }

  testWidgets('a narrow phone: the line where the history starts wraps instead of running off the screen', (t) async {
    // A contact just linked, as in the live test: no messages yet, so the line where the history starts shows.
    final m = await _model(FakeDaemon(contacts: [emily]));
    // The conversation on iPhone Duo's outer screen is ~300 px wide inside its margins; 320 leaves less.
    await _app(t, m, const Size(320, 640));
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();
    expect(find.byType(ChatView), findsOneWidget);
    expect(find.textContaining('start of history'), findsOneWidget);
    expect(t.takeException(), isNull, reason: 'the history start line in a narrow conversation');
  });

  // The keyboard comes up because a field took focus, and on a short screen it switches the dialog and the list to
  // their scrolling layouts. The focused field must survive that switch: rebuilt anew, it loses its focus, the keyboard
  // goes, and in the simulator the text being typed went nowhere (the join form then said the link was missing).
  testWidgets('the keyboard coming up keeps the focused field of the join form and of the search', (t) async {
    final m = await _model(FakeDaemon());
    await _app(t, m, const Size(402, 780), platform: _FakePlatform(canScan: false));

    await t.tap(find.byKey(const Key('phone-add-contact')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('phone-paste-link')));
    await t.pumpAndSettle();
    // The name field: the link field would take its focus back anyway, as it asks for it when built.
    await t.enterText(find.byKey(const Key('join-label')), 'Mia');
    await t.pump();
    bool focused(String key) =>
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<TextField>()?.key == Key(key);
    expect(focused('join-label'), isTrue);

    t.view.viewInsets = const FakeViewPadding(bottom: 336);
    await t.pumpAndSettle();
    expect(focused('join-label'), isTrue, reason: 'the name field lost its focus when the keyboard came up');
    t.testTextInput.enterText('Mia Chen');
    await t.pump();
    expect(find.text('Mia Chen'), findsOneWidget);

    // The search above the list, on a screen short enough that the keyboard makes the header scroll with the list.
    t.view.viewInsets = FakeViewPadding.zero;
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await _resize(t, const Size(466, 678));
    await t.tap(find.byType(TextField).first);
    await t.pump();
    final search = FocusManager.instance.primaryFocus;
    expect(search?.context?.findAncestorWidgetOfExactType<TextField>(), isNotNull);
    t.view.viewInsets = const FakeViewPadding(bottom: 336);
    await t.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus, same(search), reason: 'the search lost its focus when the keyboard came up');
    expect(search!.hasPrimaryFocus, isTrue);
  });

  testWidgets('a new node opens on the chat list with no tour; Settings shows it, without the AI apps step (D-170)',
      (t) async {
    final dir = Directory.systemTemp.createTempSync('antenna-phone-tour-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final look = Appearance.load(AppearanceStore('${dir.path}/window.json'));
    final en = l10nFor('en');
    final m = await _model(FakeDaemon());
    t.view.physicalSize = _phone;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: _FakePlatform())));
    for (var i = 0; i < 3; i++) {
      await t.pump(const Duration(milliseconds: 300));
    }
    expect(find.byKey(const Key('tour-line')), findsNothing, reason: 'a phone starts on the list, as messengers do');
    // One title and one way to add a contact: the bar's, not the list's own header under it
    expect(find.text(en.listEmptyTitle), findsOneWidget);
    expect(find.byKey(const Key('new-link')), findsNothing);
    expect(find.byKey(const Key('phone-add-contact')), findsOneWidget);
    expect(find.byKey(const Key('list-have-link')), findsOneWidget, reason: 'as plain as Invite');

    // Settings → Show the tour again: back on the Chats tab, the chat list, then the bar's add button.
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await t.pump(const Duration(milliseconds: 300));
    // Settings → Help; the tour closes the page and runs over the chat list
    await openSettingsCategory(t, 'help');
    await t.ensureVisible(find.byKey(const Key('tour-show')));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(const Key('tour-show')));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('tour-chats')), findsOneWidget);
    expect(t.widget<Text>(find.byKey(const Key('tour-count'))).data, en.tourStepOf(1, 2));
    expect(find.byType(ContactList), findsOneWidget);
    await t.tap(find.byKey(const Key('tour-next')));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('tour-invite')), findsOneWidget, reason: 'no AI apps step on a phone');
    await t.tap(find.byKey(const Key('tour-next')));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('tour-line')), findsNothing, reason: 'Done on the last step closes it');
  });

  testWidgets('a node already in use, or no settings file, gets no tour on the phone', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    await _app(t, m, _phone);
    await t.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('tour-line')), findsNothing);
  });

  testWidgets('the attach button on the phone picks a photo, which waits in the composer (D-158, D-159)', (t) async {
    final dir = Directory.systemTemp.createTempSync('antenna-phone-photo-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final photo = File('${dir.path}/IMG_0001.jpg')..writeAsBytesSync(const [0xff, 0xd8, 0xff, 0xe0, 0, 16]);
    final platform = _FakePlatform()..photo = photo.path;
    final before = FileChooser.instance;
    FileChooser.instance = PhoneMediaChooser(platform);
    addTearDown(() => FileChooser.instance = before);
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    await _app(t, m, _phone, platform: platform);
    await t.tap(find.byKey(Key('contact-${emily.label}')));
    await t.pumpAndSettle();

    // The staging copy is real file work: let it run outside the fake clock.
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('attach')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await t.pump(const Duration(milliseconds: 300));
    expect(platform.picks, 1);
    expect(find.byKey(const Key('staged-attachments')), findsOneWidget);
    expect(m.stagedOf(emily.linkId).map((a) => a.name), contains('IMG_0001.jpg'));

    // Closing the picker stages nothing.
    platform.photo = null;
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('attach')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await t.pump(const Duration(milliseconds: 300));
    expect(m.stagedOf(emily.linkId), hasLength(1));
  });

  testWidgets('the Chats search field opens the search page across every chat', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()))..phone = true;
    await _app(t, m, _phone);
    expect(find.byType(SearchPage), findsNothing);
    await t.tap(find.byKey(const Key('list-search')));
    await t.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    expect(find.byKey(const Key('search-field')), findsOneWidget);
  });
}
