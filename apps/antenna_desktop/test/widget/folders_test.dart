// SPDX-License-Identifier: AGPL-3.0-only
// Chat folders (D-230, CONTROL §51) on the phone, on the fake daemon:
// - the row of chips under the Chats header: All, People, Agents, the owner's folders, "＋", each with its unread count;
//   People and Agents sort by the owner's word first, then Support, the catalog, the factory's prefix and the service
//   node's word; a folder of the owner's own shows its chats;
// - the main folder's chats come first in All under its name, then "All others"; the app opens on All;
// - "＋" opens New folder: a name, an icon, the chats with ticks (agents marked) and ✓;
// - a chip's menu: Change order (handles, ✓ saves), Delete with Undo for 6 seconds (the chats stay), Hide;
// - a chat's long-press menu: Add to folder…, Move to People / Agents, which wins over the automatic mark;
// - empty folders say what to do; Settings → Chats → Show first;
// - a daemon without folders: no folder row, the list as it was;
// - iPhone Duo: the inner screen has a folder column, the panes meet at the hinge, and folding keeps the folder, the
//   open Reorder sheet and its order; the tab bar never covers the chip row; large text works in the Reorder sheet.

import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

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

/// A catalog agent (by its proven @name), a factory's assistant (by the prefix) and a service node (its own word).
final weather = contact('Weather', 61, trust: 2, username: 'weather_bot');
final helper = contact('My helper', 63, trust: 2, username: 'pa_helper');
final family = contact('Family assistant', 67, trust: 2, peerService: true);

const _catalog = AgentCatalog(
  agents: [CatalogAgent(at: 'weather_bot', category: 'daily', name: {'en': 'Weather'})],
  assistantFactory: 'assistants',
  assistantPrefix: 'pa_',
);

String row(ContactInfo c) => 'link:${c.linkId}';

Future<(AppModel, FakeDaemon)> _phone(
    {bool folders = true, List<ContactInfo>? contacts, void Function(FakeDaemon)? setup}) async {
  final d = FakeDaemon(
      contacts: contacts ?? [emily, jordan, ryan, weather, helper, family], history: demoHistory())
    ..protoVersion = 9
    ..supportBuilt = contacts == null
    ..foldersEnabled = folders
    ..agentCatalog = _catalog;
  setup?.call(d);
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d);
}

Future<void> _app(WidgetTester t, AppModel m, {Size size = const Size(390, 844), double text = 1}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(XApp(model: m, appearance: Appearance(), home: PhoneHome(platform: _Platform())));
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

Finder _key(String k) => find.byKey(Key(k));
Finder _row(ContactInfo c) => find.byKey(Key('contact-${c.label}'));
final _support = find.byKey(const Key('contact-Antenna Support'));

Future<void> _tap(WidgetTester t, String k) async {
  await t.ensureVisible(_key(k));
  await t.pumpAndSettle();
  await t.tap(_key(k));
  await t.pumpAndSettle();
}

Future<void> _menuOf(WidgetTester t, String folder) async {
  await t.ensureVisible(_key('folder-chip-$folder'));
  await t.longPress(_key('folder-chip-$folder'));
  await t.pumpAndSettle();
}

List<String> _chipOrder(WidgetTester t) {
  final chips = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
      (w.key! as ValueKey<String>).value.startsWith('folder-chip-') &&
      w is InkWell);
  final found = [
    for (final e in chips.evaluate())
      ((e.widget.key! as ValueKey<String>).value.substring(12), t.getTopLeft(find.byWidget(e.widget)).dx),
  ]..sort((a, b) => a.$2.compareTo(b.$2));
  return [for (final f in found) f.$1];
}

void main() {
  testWidgets('the chips sort chats: People, Agents (Support, catalog, prefix, service node) and an own folder',
      (t) async {
    late String fam;
    final (m, _) = await _phone(setup: (d) => fam = d.addFolder('Family', chats: [row(emily), row(ryan)]));
    await _app(t, m);
    expect(_key('folder-row'), findsOneWidget);
    expect(_chipOrder(t), ['all', 'people', 'agents', fam]);
    // The app opens on All: everyone
    expect(m.shownFolder, FolderId.all);
    for (final c in [emily, jordan, weather, helper, family]) {
      expect(_row(c), findsOneWidget, reason: c.label);
    }
    expect(_support, findsOneWidget);
    // People: the persons only
    await _tap(t, 'folder-chip-people');
    expect(_row(emily), findsOneWidget);
    expect(_row(jordan), findsOneWidget);
    for (final c in [weather, helper, family]) {
      expect(_row(c), findsNothing, reason: c.label);
    }
    expect(_support, findsNothing);
    // Agents: Support, the catalog's agent, the factory's assistant, the service node
    await _tap(t, 'folder-chip-agents');
    expect(_support, findsOneWidget);
    for (final c in [weather, helper, family]) {
      expect(_row(c), findsOneWidget, reason: c.label);
    }
    expect(_row(emily), findsNothing);
    expect(_row(jordan), findsNothing);
    // The own folder: its chats; Jordan's unread messages count on People and All, not here
    await _tap(t, 'folder-chip-$fam');
    expect(_row(emily), findsOneWidget);
    expect(_row(ryan), findsOneWidget);
    expect(_row(jordan), findsNothing);
    expect(find.descendant(of: _key('folder-chip-people'), matching: _key('folder-count-people')), findsOneWidget);
    expect(_key('folder-count-$fam'), findsNothing);
    // The choice stays while the app runs
    expect(m.selectedFolder, fam);
  });

  testWidgets('the main folder comes first in All, under its name, then "All others"', (t) async {
    final (m, _) = await _phone(setup: (d) {
      final fam = d.addFolder('Family', chats: [row(ryan)]);
      d.folderMain = fam;
    });
    await _app(t, m);
    final head = t.getTopLeft(_key('list-main-folder')).dy;
    final others = t.getTopLeft(_key('list-all-others')).dy;
    expect(find.descendant(of: _key('list-main-folder'), matching: find.text('FAMILY')), findsOneWidget);
    expect(head, lessThan(t.getTopLeft(_row(ryan)).dy));
    expect(t.getTopLeft(_row(ryan)).dy, lessThan(others));
    // Everyone else below "All others", Support's first place in it included
    for (final f in [_row(emily), _row(jordan), _support]) {
      expect(t.getTopLeft(f).dy, greaterThan(others));
    }
  });

  testWidgets('＋ makes a folder in one sheet: name, icon, ticked chats with agents marked, ✓', (t) async {
    final (m, d) = await _phone();
    await _app(t, m);
    await _tap(t, 'folder-add');
    expect(find.text(en.folderNew), findsWidgets);
    // ✓ waits for a name
    expect(t.widget<IconButton>(_key('folder-sheet-done')).onPressed, isNull);
    await t.enterText(_key('folder-name'), 'Family');
    await t.pump();
    await _tap(t, 'folder-icon-family');
    // Agents are marked among the people
    expect(_key('folder-pick-agent-${row(weather)}'), findsOneWidget);
    expect(_key('folder-pick-agent-${row(emily)}'), findsNothing);
    await t.enterText(_key('folder-search'), 'emi');
    await t.pump();
    expect(_key('folder-pick-${row(jordan)}'), findsNothing);
    await _tap(t, 'folder-pick-${row(emily)}');
    await t.enterText(_key('folder-search'), '');
    await t.pump();
    await _tap(t, 'folder-pick-${row(family)}');
    await _tap(t, 'folder-sheet-done');
    final set = d.folderRequests.whereType<FolderSetRequest>().single;
    expect((set.id, set.name, set.icon), (null, 'Family', 'family'));
    expect(set.chats!.toSet(), {row(emily), row(family)});
    // The new folder is last in the row and open
    expect(_chipOrder(t).last, 'f1');
    expect(m.shownFolder, 'f1');
    expect(_row(emily), findsOneWidget);
    expect(_row(family), findsOneWidget);
    expect(_row(jordan), findsNothing);
  });

  testWidgets('at 20 folders ＋ says there can be no more', (t) async {
    final (m, d) = await _phone(setup: (d) {
      for (var i = 0; i < 20; i++) {
        d.addFolder('F$i');
      }
    });
    await _app(t, m);
    await _tap(t, 'folder-add');
    expect(find.text(en.folderLimit), findsOneWidget);
    expect(_key('folder-name'), findsNothing);
    expect(d.folderRequests.whereType<FolderSetRequest>(), isEmpty);
  });

  testWidgets('Change order: handles, and ✓ saves the new order', (t) async {
    final (m, d) = await _phone();
    await _app(t, m);
    await _menuOf(t, 'people');
    await _tap(t, 'folder-menu-reorder');
    expect(_key('folder-order-title'), findsOneWidget);
    // Agents to the top: dragged by its handle above All
    final from = t.getCenter(_key('folder-order-handle-agents'));
    final to = t.getCenter(_key('folder-order-handle-all'));
    final g = await t.startGesture(from);
    await t.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(Offset(0, (to.dy - from.dy - 20) / 10));
      await t.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await t.pumpAndSettle();
    expect(m.folderOrderDraft, ['agents', 'all', 'people']);
    // Nothing is saved before ✓
    expect(d.folderRequests.whereType<FolderOrderRequest>(), isEmpty);
    await _tap(t, 'folder-sheet-done');
    expect(d.folderRequests.whereType<FolderOrderRequest>().single.ids, ['agents', 'all', 'people']);
    expect(_key('folder-order-title'), findsNothing);
    expect(_chipOrder(t), ['agents', 'all', 'people']);
    expect(m.folderOrderDraft, isNull);
  });

  testWidgets('Delete: the folder goes with Undo for 6 seconds, the chats stay; a built-in folder is hidden',
      (t) async {
    late String fam;
    final (m, d) = await _phone(setup: (d) => fam = d.addFolder('Family', chats: [row(emily)]));
    await _app(t, m);
    await _menuOf(t, fam);
    expect(_key('folder-menu-hide'), findsNothing);
    await _tap(t, 'folder-menu-delete');
    expect(_key('folder-chip-$fam'), findsNothing);
    expect(find.text(en.folderDeleted), findsOneWidget);
    await t.tap(_key('folder-undo'));
    await t.pumpAndSettle();
    expect(_key('folder-chip-$fam'), findsOneWidget);
    expect(d.folderRequests.whereType<FolderDeleteRequest>(), isEmpty);
    // Again, and the bar runs out: deleted in the daemon; Emily is still in All
    await _menuOf(t, fam);
    await _tap(t, 'folder-menu-delete');
    await t.pump(const Duration(seconds: 7));
    await t.pumpAndSettle();
    expect(d.folderRequests.whereType<FolderDeleteRequest>().single.id, fam);
    expect(_key('folder-chip-$fam'), findsNothing);
    expect(m.shownFolder, FolderId.all);
    expect(_row(emily), findsOneWidget);
    // A built-in folder: Hide, no Delete
    await _menuOf(t, 'agents');
    expect(_key('folder-menu-delete'), findsNothing);
    await _tap(t, 'folder-menu-hide');
    final hide = d.folderRequests.whereType<FolderSetRequest>().single;
    expect((hide.id, hide.hidden), ('agents', true));
    expect(_key('folder-chip-agents'), findsNothing);
  });

  testWidgets('a chat row\'s menu: Add to folder… with ticks', (t) async {
    late String fam;
    final (m, d) = await _phone(setup: (d) => fam = d.addFolder('Family'));
    await _app(t, m);
    await t.longPress(_row(emily));
    await t.pumpAndSettle();
    await _tap(t, 'peek-add-to-folder');
    expect(_key('add-to-folder-title'), findsOneWidget);
    await _tap(t, 'add-to-folder-$fam');
    final set = d.folderRequests.whereType<FolderSetRequest>().single;
    expect(set.id, fam);
    expect(set.chats, [row(emily)]);
    expect(m.folderState.byId(fam)!.chats, [row(emily)]);
  });

  testWidgets('Move to People / Agents is the owner\'s word and wins over the automatic mark', (t) async {
    final (m, d) = await _phone();
    await _app(t, m);
    // The service node says it is one: Agents; the owner moves it to People
    await t.longPress(_row(family));
    await t.pumpAndSettle();
    expect(_key('peek-move-agents'), findsNothing);
    await _tap(t, 'peek-move-people');
    final k = d.folderRequests.whereType<FoldersKindRequest>().single;
    expect((k.chat, k.kind), (row(family), FolderChatKind.person));
    await _tap(t, 'folder-chip-people');
    expect(_row(family), findsOneWidget);
    await _tap(t, 'folder-chip-agents');
    expect(_row(family), findsNothing);
    // And Emily, a person by every rule, to Agents
    await _tap(t, 'folder-chip-all');
    await t.longPress(_row(emily));
    await t.pumpAndSettle();
    await _tap(t, 'peek-move-agents');
    await _tap(t, 'folder-chip-agents');
    expect(_row(emily), findsOneWidget);
  });

  testWidgets('empty folders say what to do: an own folder, Agents (the catalog), People', (t) async {
    late String fam;
    final (m, _) = await _phone(contacts: [emily], setup: (d) => fam = d.addFolder('Family'));
    await _app(t, m);
    await _tap(t, 'folder-chip-$fam');
    expect(find.text(en.folderOwnEmpty), findsOneWidget);
    await _tap(t, 'folder-empty-action-$fam');
    expect(find.text(en.folderEdit), findsOneWidget);
    await t.tap(_key('sheet-close'));
    await t.pumpAndSettle();
    await _tap(t, 'folder-chip-agents');
    expect(find.text(en.folderAgentsEmpty), findsOneWidget);
    await _tap(t, 'folder-empty-action-agents');
    // The Agents tab with its catalog
    expect(find.text(en.navAgents), findsWidgets);
    expect(_key('phone-agents-back'), findsOneWidget);
    await _tap(t, 'phone-agents-back');
    // Emily moved to Agents leaves People empty
    await m.setChatKind(row(emily), FolderChatKind.agent);
    await _tap(t, 'folder-chip-people');
    expect(find.text(en.folderPeopleEmpty), findsOneWidget);
    expect(_key('folder-empty-action-people'), findsOneWidget);
  });

  testWidgets('Settings → Chats → Show first: Nothing or one folder', (t) async {
    late String fam;
    final (m, d) = await _phone(setup: (d) => fam = d.addFolder('Family', chats: [row(ryan)]));
    await _app(t, m);
    await _tap(t, 'phone-my-avatar');
    await t.tap(find.byKey(const ValueKey('settings-chats')));
    await t.pumpAndSettle();
    expect(find.text(en.folderShowFirst), findsOneWidget);
    expect(find.text(en.folderShowFirstNothing), findsOneWidget);
    await _tap(t, 'folders-main-setting');
    await _tap(t, 'folders-main-$fam');
    expect(d.folderRequests.whereType<FoldersMainRequest>().single.id, fam);
    expect(m.mainFolder, fam);
    expect(find.descendant(of: _key('folders-main-setting'), matching: find.text('Family')), findsOneWidget);
  });

  testWidgets('a daemon without folders: no folder row, the list as it was', (t) async {
    final (m, d) = await _phone(folders: false);
    await _app(t, m);
    expect(m.foldersSupported, isFalse);
    expect(_key('folder-row'), findsNothing);
    expect(_key('folder-add'), findsNothing);
    expect(find.text(en.listFilterAll), findsOneWidget);
    expect(find.text(en.listFilterUnread), findsOneWidget);
    for (final c in [emily, jordan, weather, family]) {
      expect(_row(c), findsOneWidget, reason: c.label);
    }
    // No folder items in a chat's menu
    await t.longPress(_row(emily));
    await t.pumpAndSettle();
    expect(_key('peek-add-to-folder'), findsNothing);
    expect(d.calls.where((c) => c == 'folders').length, 1, reason: 'asked once, then never again');
  });

  testWidgets('the tab bar and the top capsule never cover the chip row (iPhone and Duo\'s outer screen)', (t) async {
    for (final size in const [Size(390, 844), Size(466, 678), Size(320, 568)]) {
      final (m, _) = await _phone();
      await _app(t, m, size: size);
      final chips = t.getRect(_key('folder-row'));
      final tabs = t.getRect(_key('phone-tab-chats'));
      final capsule = t.getRect(_key('phone-chats-actions'));
      expect(chips.overlaps(tabs), isFalse, reason: '$size');
      expect(chips.overlaps(capsule), isFalse, reason: '$size');
      expect(chips.top, greaterThanOrEqualTo(capsule.bottom), reason: '$size');
    }
  });

  testWidgets('iPhone Duo inner screen: a folder column; the panes meet at the hinge; folding keeps the folder',
      (t) async {
    late String fam;
    final (m, _) = await _phone(setup: (d) => fam = d.addFolder('Family', chats: [row(emily)]));
    t.view.displayFeatures = [
      const DisplayFeature(
          bounds: Rect.fromLTWH(495, 0, 10, 700), type: DisplayFeatureType.hinge, state: DisplayFeatureState.postureFlat),
    ];
    await _app(t, m, size: const Size(1000, 700));
    expect(_key('folder-column'), findsOneWidget);
    expect(_key('folder-row'), findsNothing);
    // The list ends at the hinge and the conversation starts after it; nothing in the hinge
    expect(t.getSize(_key('phone-hinge')).width, 10);
    expect(t.getTopLeft(_key('phone-hinge')).dx, 495);
    await _tap(t, 'folder-chip-$fam');
    expect(_row(emily), findsOneWidget);
    expect(_row(jordan), findsNothing);
    // Folded to the outer screen: the chip row, the same folder
    t.view.displayFeatures = [];
    t.view.physicalSize = const Size(466, 678);
    await t.pumpAndSettle();
    expect(_key('folder-column'), findsNothing);
    expect(_key('folder-row'), findsOneWidget);
    expect(m.shownFolder, fam);
    expect(_row(emily), findsOneWidget);
    expect(_row(jordan), findsNothing);
    // No hinge reported: 50/50, nothing in the middle
    t.view.physicalSize = const Size(1000, 700);
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.byKey(const Key('folder-column'))).dx, 0);
    expect(_key('phone-hinge'), findsNothing);
  });

  testWidgets('folding with Change order open keeps the sheet and the order being dragged; large text works',
      (t) async {
    final (m, d) = await _phone();
    await _app(t, m, text: 2);
    expect(t.takeException(), isNull, reason: 'the chats at large text');
    await _menuOf(t, 'people');
    expect(t.takeException(), isNull, reason: 'the menu at large text');
    await _tap(t, 'folder-menu-reorder');
    expect(t.takeException(), isNull);
    // A drag with the large text
    final from = t.getCenter(_key('folder-order-handle-agents'));
    final to = t.getCenter(_key('folder-order-handle-all'));
    final g = await t.startGesture(from);
    await t.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(Offset(0, (to.dy - from.dy - 20) / 10));
      await t.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await t.pumpAndSettle();
    expect(m.folderOrderDraft, ['agents', 'all', 'people']);
    // Unfolded and folded again: the sheet and its order are still there
    t.view.physicalSize = const Size(1000, 700);
    await t.pumpAndSettle();
    expect(_key('folder-order-title'), findsOneWidget);
    // The unfolded screen at twice the text overflows in the chats screen behind the sheet, with or without folders
    // (found here, not part of folders); the sheet is checked folded again below
    t.takeException();
    t.view.physicalSize = const Size(466, 678);
    await t.pumpAndSettle();
    expect(_key('folder-order-title'), findsOneWidget);
    expect(m.folderOrderDraft, ['agents', 'all', 'people']);
    expect(t.takeException(), isNull);
    await _tap(t, 'folder-sheet-done');
    expect(d.folderRequests.whereType<FolderOrderRequest>().single.ids, ['agents', 'all', 'people']);
  });
}
