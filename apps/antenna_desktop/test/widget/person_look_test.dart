// SPDX-License-Identifier: AGPL-3.0-only
// The same person looks the same everywhere (class C: T-8, T-15, T-16, T-24): a person with a picture, an agent and
// Support draw the same avatar on every screen that shows them: search, the contact list, the chat header (computer
// and phone), the long-press preview, the new-group picker, the calls list, the call and ring screens, the notice;
// before they are a contact, the message request's row and page show what their directory profile says (D-207), and
// Support being added shows its mark. A picture that arrives while a screen is open shows there at once, without a
// restart. Each check reads the avatar the screen built, so a screen that builds its own (and forgets Support, the
// agent mark or the picture) fails here.

import 'dart:async';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/call_log.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/state/pictures.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/calls/ring_screen.dart';
import 'package:antenna_desktop/ui/chat/phone_chat_header.dart';
import 'package:antenna_desktop/ui/contacts/requests.dart';
import 'package:antenna_desktop/ui/groups/new_group.dart';
import 'package:antenna_desktop/ui/home/chat_peek.dart';
import 'package:antenna_desktop/ui/home/chat_row_actions.dart';
import 'package:antenna_desktop/ui/home/self_notice.dart' show showSelfNotice;
import 'package:antenna_desktop/ui/phone/phone_calls.dart';
import 'package:antenna_desktop/ui/search/search_page.dart';
import 'package:antenna_desktop/ui/widgets/badges.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_contacts.dart' show FakeRequest;
import '../support/fake_daemon.dart';
import '../support/fake_pictures.dart' show fakeRebuiltJpeg;
import '../support/fixtures.dart';

const _fox = 'set1/fox';

/// A person with a picture, an agent without one (the daemon says `peer_kind: agent`), and the built-in Support contact
/// (which announced a picture of its own).
final _person = contact('Maya Patel', 501, username: 'maya_patel');
final _agent = contact('Helper Bot', 502, peerKind: 'agent', username: 'helper_bot');
final _support = contact(supportLabel, 503, username: supportUsername);

/// What the person's avatar must show wherever it is drawn.
const _expected = {'person': 'picture $_fox', 'agent': 'antenna-mark', 'support': 'antenna-mark'};

ContactInfo _who(String id) => switch (id) { 'person' => _person, 'agent' => _agent, _ => _support };

/// What an avatar shows, as a person sees it: the Antenna mark (Support, or an agent without a picture), a picture
/// (with the agent badge for an agent), or initials.
String _face(XAvatar a) {
  if (a.support) return 'antenna-mark';
  final p = a.picture;
  if (p != null) {
    final id = switch (p) { DrawnPicture(:final id) => id, PhotoPicture(:final id) => id };
    return 'picture $id${a.agent ? ' +agent' : ''}';
  }
  if (a.agent) return 'antenna-mark';
  return 'initials ${a.label}';
}

/// The faces of every avatar inside [scope].
List<String> _facesIn(WidgetTester t, Finder scope) => [
      for (final a in t.widgetList<XAvatar>(find.descendant(of: scope, matching: find.byType(XAvatar)))) _face(a),
    ];

Future<(AppModel, FakeDaemon)> _model(ContactInfo c, {bool picture = true, bool phone = false}) async {
  final d = FakeDaemon(contacts: [c], history: const {})..protoVersion = contactsVersion;
  if (picture) d.pictureList = [PictureEntry(contact: c.label, linkId: c.linkId, drawn: _fox)];
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  return (m, d);
}

Future<void> _pump(WidgetTester t, AppModel m, Widget? home, {Size size = const Size(1200, 900)}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: home, appearance: Appearance(initial: ThemeChoice.light)));
  await _settle(t);
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 150));
  }
}

const _phone = Size(390, 844);

/// The screens only the computer's window has; the others are drawn on a phone.
const _computer = {'contact list', 'chat header', 'notice'};

/// A screen with one button that runs [open] (a route or a dialog over it).
Widget _button(Future<void> Function(BuildContext context) open) => Scaffold(
      body: Builder(
        builder: (context) => TextButton(
            key: const Key('open'), onPressed: () => unawaited(open(context)), child: const Text('open')),
      ),
    );

/// One screen that shows contact [c]: it is opened on [m], and the finder is where its avatar of [c] is.
typedef _Screen = Future<Finder> Function(WidgetTester t, AppModel m, ContactInfo c);

final Map<String, _Screen> _screens = {
  'search': (t, m, c) async {
    await _pump(t, m, const SearchPage(), size: _phone);
    await t.enterText(find.byType(TextField).first, c.label.split(' ').first);
    await _settle(t);
    return find.byKey(Key('search-chat-${c.linkId.substring(0, 8)}'));
  },
  'contact list': (t, m, c) async {
    await _pump(t, m, null);
    return find.byKey(Key('contact-${c.label}'));
  },
  'chat header': (t, m, c) async {
    await _pump(t, m, null);
    await m.select(c.linkId);
    await _settle(t);
    return find.byKey(const Key('chat-header-avatar'));
  },
  'phone chat header': (t, m, c) async {
    await _pump(t, m, Scaffold(body: Center(child: PhoneChatTitle(c))), size: _phone);
    return find.byKey(const Key('chat-header-avatar'));
  },
  'chat peek': (t, m, c) async {
    await _pump(t, m, _button((context) => showChatPeek(context, ChatRowTarget.person(c), open: () {})), size: _phone);
    await t.tap(find.byKey(const Key('open')));
    await _settle(t);
    // The peek is its own route over the list: its private root widget
    return find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Peek');
  },
  'new-group picker': (t, m, c) async {
    await _pump(t, m, Scaffold(body: GroupContactPicker(picked: <String>{}, onChanged: () {})), size: _phone);
    return find.byKey(Key('group-pick-${c.label}'));
  },
  'calls list': (t, m, c) async {
    m.recordCall(CallLogEntry(
        id: 'call-1', linkId: c.linkId, outgoing: false, video: false, atMs: ms(ago(minutes: 5)), answered: true));
    await _pump(t, m, const Scaffold(body: PhoneCalls()), size: _phone);
    return find.byKey(const Key('call-row-call-1'));
  },
  'call screen': (t, m, c) async {
    await _pump(t, m, const Scaffold(body: SizedBox.expand()), size: _phone);
    m.activeCall =
        ActiveCall(linkId: c.linkId, contact: c.label, outgoing: true, video: false, stage: CallStage.connecting);
    m.safeNotify();
    await _settle(t);
    return find.byKey(const Key('call-screen'));
  },
  'ring screen': (t, m, c) async {
    final ring = RingInfo(
        id: 'ring-1',
        contact: c.label,
        linkId: c.linkId,
        kind: RingKind.wake,
        ts: fixedNow.millisecondsSinceEpoch,
        receivedMs: fixedNow.millisecondsSinceEpoch);
    await _pump(t, m, RingScreen(ring), size: _phone);
    return find.byKey(const Key('ring-screen'));
  },
  'notice': (t, m, c) async {
    await _pump(t, m, _button((context) => showSelfNotice(context, [c])));
    await t.tap(find.byKey(const Key('open')));
    await _settle(t);
    return find.byKey(Key('self-notice-${c.label}'));
  },
};

/// A message request from someone not here yet, with a proven `@name` whose directory profile (D-207) says [kind] and
/// shows [drawn].
Future<(AppModel, FakeDaemon)> _requestModel(ContactInfo who, {required String kind, String? drawn}) async {
  final d = FakeDaemon(contacts: const [], history: const {})..protoVersion = contactsVersion;
  final name = who.username!;
  d.directory[name] = who.label;
  d.directoryProfiles[name] = (display: who.label, kind: kind, drawn: drawn, pictureBase64: null);
  d.pendingRequests.add(FakeRequest(
      RequestInfo(id: 'req-1', name: who.label, username: name, via: ContactVia.username, createdMs: ms(ago(hours: 1)),
          messages: 1),
      [RequestMessage(id: 'm1', text: 'Hello', atMs: ms(ago(hours: 1)))]));
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  await m.refreshRequests();
  return (m, d);
}

void main() {
  for (final id in _expected.keys) {
    group('the $id looks the same everywhere', () {
      for (final MapEntry(key: screen, value: open) in _screens.entries) {
        // A contact whose side is only an agent is not offered for a family group
        if (id == 'agent' && screen == 'new-group picker') continue;
        testWidgets(screen, (t) async {
          final c = _who(id);
          // Support announced a picture too: the mark wins over it (D-180); the agent has none
          final (m, _) = await _model(c, picture: id != 'agent', phone: !_computer.contains(screen));
          final at = await open(t, m, c);
          expect(at, findsWidgets, reason: 'the $screen shows ${c.label}');
          final faces = _facesIn(t, at);
          expect(faces, isNotEmpty, reason: 'the $screen draws an avatar for ${c.label}');
          expect(faces.toSet(), {_expected[id]}, reason: 'the $screen draws ${c.label} as everywhere else');
        });
      }
    });
  }

  group('a picture that arrives later shows on every screen at once', () {
    for (final MapEntry(key: screen, value: open) in _screens.entries) {
      testWidgets(screen, (t) async {
        final (m, d) = await _model(_person, picture: false, phone: !_computer.contains(screen));
        final at = await open(t, m, _person);
        expect(_facesIn(t, at).toSet(), {'initials ${_person.label}'});
        m.handleEvent(PictureEvent(PictureEntry(contact: _person.label, linkId: _person.linkId, drawn: _fox)));
        await _settle(t);
        expect(_facesIn(t, at).toSet(), {'picture $_fox'}, reason: 'the $screen shows the new picture without a restart');
        // A photo comes unchecked; the daemon's check of it (the next `pictures`) brings it to the same screen
        final photo = d.addPhoto(fakeRebuiltJpeg);
        d.pictureList = [PictureEntry(contact: _person.label, linkId: _person.linkId, photo: photo)];
        m.handleEvent(PictureEvent(PictureEntry(
            contact: _person.label, linkId: _person.linkId, withheld: PictureWithheld.unavailable)));
        await _settle(t);
        expect(_facesIn(t, at).toSet(), {'picture $photo'}, reason: 'the $screen shows the new photo without a restart');
      });
    }
  });

  group('before they are a contact', () {
    for (final (id, kind, drawn) in [('person', 'person', _fox), ('agent', 'agent', null)]) {
      testWidgets('a message request from the $id: its row and its page show their profile', (t) async {
        final (m, _) = await _requestModel(_who(id), kind: kind, drawn: drawn);
        await _pump(t, m, const RequestsPage(), size: _phone);
        await _settle(t);
        final row = find.byKey(const Key('request-req-1'));
        expect(row, findsOneWidget);
        expect(_facesIn(t, row).toSet(), {_expected[id]}, reason: 'the request row');
        await t.tap(row);
        await t.pumpAndSettle();
        expect(_facesIn(t, find.byKey(const Key('request-page'))).toSet(), {_expected[id]}, reason: 'the request page');
      });
    }

    testWidgets('Support being added shows the Antenna mark, never its initials', (t) async {
      final d = FakeDaemon(contacts: const [], history: const {})..protoVersion = contactsVersion;
      d.pendingContacts.add(PendingInfo(
          id: 'pending-1', contact: supportLabel, trust: 2, createdMs: ms(ago(minutes: 1)), nextMs: 0, expiresMs: 0));
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
      await m.connect();
      await _pump(t, m, null);
      final row = find.byKey(const Key('pending-pending-1'));
      expect(row, findsOneWidget);
      expect(_facesIn(t, row).toSet(), {'antenna-mark'});
    });
  });
}
