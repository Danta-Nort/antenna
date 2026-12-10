// SPDX-License-Identifier: AGPL-3.0-only
// The phone's contact page, as Signal's (the owner, 2026-12-01): a sheet from the chat's bar with ✕ top left and Edit
// top right (my own name for them), the picture and the name (its details: the @name), round buttons in Signal's order
// (Video, Voice, Mute, Search), a card with Nickname, Notifications and the security code, All media with four
// thumbnails and See all (the tabs Media, Files, Voice and Links), the groups in common, Closeness and Wake, and a red
// card (Block, Delete).

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/contact/phone_media_page.dart' show linksIn;
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final en = l10nFor('en');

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

final class _Engine implements CallEngine {
  @override
  Future<CallPeer> open({required List<IceServer> servers, required bool relayOnly, required bool video}) =>
      throw const CallMediaDenied(false);
}

FileInfo _img(int seed, int minutes) => demoFile(seed,
    from: emily,
    name: 'photo-$seed.jpg',
    size: 1000 + seed,
    mime: 'image/jpeg',
    state: 'accepted',
    verdict: 'clean',
    dest: 'shared',
    at: ago(minutes: minutes));

FileInfo _file(int seed, String name, String mime) => demoFile(seed,
    from: emily, name: name, size: 2000 + seed, mime: mime, state: 'accepted', verdict: 'clean', dest: 'shared',
    at: ago(minutes: 30 - seed));

/// [more] adds files and messages to Emily's chat before the app connects.
Future<(AppModel, FakeDaemon)> _open(WidgetTester t, {void Function(FakeDaemon d)? more}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = 8;
  // Emily and I are in the family group
  final family = demoFamily();
  d.groupList.add(GroupInfo(
    groupId: family.groupId,
    name: family.name,
    status: family.status,
    epoch: family.epoch,
    members: [...family.members, GroupMember(memberId: demoMember(6), contact: emily.label, linkId: emily.linkId)],
  ));
  final imgs = [for (var i = 1; i <= 5; i++) _img(i, 60 - i)];
  for (final (i, f) in imgs.indexed) {
    d.fileMap[f.id] = f;
    d.previewMap[f.id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 40, rgb: 0x203040 + i)]);
  }
  d.historyMap[emily.linkId] = [
    ...?d.historyMap[emily.linkId],
    for (final (i, f) in imgs.indexed) fileMsg(90 + i, f, ago(minutes: 60 - i)),
  ];
  more?.call(d);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true
    ..callEngine = _Engine();
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(Key('contact-${emily.label}')));
  await t.pumpAndSettle();
  await t.tap(find.byKey(const Key('chat-header-name')));
  await t.pumpAndSettle();
  return (m, d);
}

Finder _key(String k) => find.byKey(Key(k));

Future<void> _tap(WidgetTester t, String k) async {
  await t.scrollUntilVisible(_key(k), 200,
      scrollable: find.descendant(of: _key('phone-card'), matching: find.byType(Scrollable)).first);
  await t.tap(_key(k));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('a sheet: ✕, the name, the round buttons and the cards in order', (t) async {
    await _open(t);
    expect(_key('contact-card-page'), findsOneWidget);
    expect(_key('card-close'), findsOneWidget);
    expect(find.descendant(of: _key('card-name'), matching: find.text(emily.label)), findsNothing);
    expect(t.widget<Text>(_key('card-name')).data, emily.label);
    // Search in this chat is one of the round buttons now (ui/search/search_page.dart)
    // Signal's order, left to right: Video, Voice, Mute, Search
    var x = -1.0;
    for (final k in ['card-video', 'card-voice', 'card-mute', 'card-search']) {
      expect(_key(k), findsOneWidget, reason: k);
      final left = t.getTopLeft(_key(k)).dx;
      expect(left, greaterThan(x), reason: k);
      x = left;
    }
    // Edit sits top right, across from ✕
    expect(t.getTopLeft(_key('card-edit')).dx, greaterThan(t.getTopLeft(_key('card-close')).dx + 200));
    // The cards in order
    var y = -1.0;
    for (final k in ['card-settings', 'card-all-media', 'card-groups', 'card-danger']) {
      final top = t.getTopLeft(_key(k)).dy;
      expect(top, greaterThan(y), reason: k);
      y = top;
    }
    expect(find.descendant(of: _key('card-danger'), matching: _key('card-block')), findsOneWidget);
  });

  testWidgets('Nickname changes my own name for them, everywhere at once', (t) async {
    final (m, _) = await _open(t);
    await _tap(t, 'card-nickname');
    await t.enterText(find.byKey(const Key('rename-field')), 'Em');
    await t.tap(find.byKey(const Key('rename-ok')));
    await t.pumpAndSettle();
    expect(m.contactById(emily.linkId)!.label, 'Em');
    expect(t.widget<Text>(_key('card-name')).data, 'Em', reason: 'the page');
    await t.tap(_key('card-close'));
    await t.pumpAndSettle();
    expect(t.widget<Text>(_key('chat-header-title')).data, 'Em', reason: 'the chat bar');
  });

  testWidgets('Edit top right changes my own name for them', (t) async {
    final (m, _) = await _open(t);
    await t.tap(_key('card-edit'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('rename-field')), 'Em');
    await t.tap(find.byKey(const Key('rename-ok')));
    await t.pumpAndSettle();
    expect(m.contactById(emily.linkId)!.label, 'Em');
    expect(t.widget<Text>(_key('card-name')).data, 'Em');
  });

  testWidgets('All media: Media, Files and Voice each hold their own, newest first', (t) async {
    final voice = _file(10, 'voice-10.m4a', 'audio/mp4');
    final pdf = _file(11, 'plan.pdf', 'application/pdf');
    await _open(t, more: (d) {
      for (final (i, f) in [voice, pdf].indexed) {
        d.fileMap[f.id] = f;
        d.historyMap[emily.linkId]!.add(fileMsg(150 + i, f, ago(minutes: 20 - i)));
      }
    });
    await _tap(t, 'card-media');
    for (final k in ['media-tab-images', 'media-tab-files', 'media-tab-voice', 'media-tab-links']) {
      expect(_key(k), findsOneWidget, reason: k);
    }
    expect(find.text(en.cardTabVoice), findsOneWidget);
    // Media: the five photos, not the voice message or the document
    final squares = find.descendant(
        of: _key('media-grid'),
        matching: find.byWidgetPredicate(
            (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('group-media-')));
    expect(squares, findsNWidgets(5));
    expect(_key('group-media-${voice.id.substring(0, 8)}'), findsNothing);
    // Files: the document only
    await t.tap(_key('media-tab-files'));
    await t.pumpAndSettle();
    // A file by its title, never its format (D-220)
    expect(find.descendant(of: _key('media-files'), matching: find.text('plan')), findsWidgets);
    expect(find.descendant(of: _key('media-files'), matching: find.textContaining('voice-10')), findsNothing);
    // Voice: the voice message only
    await t.tap(_key('media-tab-voice'));
    await t.pumpAndSettle();
    expect(_key('media-voice'), findsOneWidget);
    expect(find.descendant(of: _key('media-voice'), matching: find.textContaining('plan')), findsNothing);
  });

  testWidgets('Links: from the daemon search; a tap opens the message in the chat, a hold copies it', (t) async {
    final link = msg(160, false, 'Tickets: https://example.com/trip?id=7.', ago(minutes: 5));
    final (m, d) = await _open(t, more: (d) => d.historyMap[emily.linkId]!.add(link));
    await _tap(t, 'card-media');
    await t.tap(_key('media-tab-links'));
    await t.pumpAndSettle();
    expect(d.calls, contains('search'));
    expect(find.text('example.com'), findsOneWidget);
    // The sentence's full stop is not part of the address
    expect(find.textContaining('id=7.'), findsNothing);
    expect(linksIn(link.text), ['https://example.com/trip?id=7']);
    String? clip;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clip = (call.arguments as Map)['text'] as String?;
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await t.longPress(_key('media-link-0'));
    await t.pumpAndSettle();
    expect(_key('media-link-copied'), findsOneWidget);
    expect(clip, 'https://example.com/trip?id=7');
    await t.tap(_key('media-link-0'));
    await t.pumpAndSettle();
    expect(_key('media-page'), findsNothing);
    expect(_key('contact-card-page'), findsNothing, reason: 'the sheet closes too: the chat is under it');
    expect(m.focusMessageId, link.id);
  });

  testWidgets('Links: none yet says so', (t) async {
    await _open(t);
    await _tap(t, 'card-media');
    await t.tap(_key('media-tab-links'));
    await t.pumpAndSettle();
    expect(find.text(en.cardLinksEmpty), findsOneWidget);
  });

  testWidgets('All media: four thumbnails; See all opens the tabs', (t) async {
    await _open(t);
    await t.scrollUntilVisible(_key('card-media-thumbs'), 200,
        scrollable: find.descendant(of: _key('phone-card'), matching: find.byType(Scrollable)).first);
    final thumbs = find.descendant(
        of: _key('card-media-thumbs'),
        matching: find.byWidgetPredicate(
            (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('picture-square-')));
    expect(thumbs, findsNWidgets(4));
    await _tap(t, 'card-media');
    expect(_key('media-page'), findsOneWidget);
    expect(_key('media-tab-images'), findsOneWidget);
    expect(_key('media-tab-files'), findsOneWidget);
  });

  testWidgets('the groups in common are listed', (t) async {
    await _open(t);
    await t.scrollUntilVisible(_key('card-groups'), 200,
        scrollable: find.descendant(of: _key('phone-card'), matching: find.byType(Scrollable)).first);
    expect(find.text(en.cardGroupsInCommon(1)), findsOneWidget);
    expect(find.descendant(of: _key('card-groups'), matching: find.text(demoFamily().name)), findsOneWidget);
  });
}
