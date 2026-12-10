// SPDX-License-Identifier: AGPL-3.0-only
// The one settings tree (T-34) and the class "settings placed by hand per screen": every setting is registered once,
// under one category, and both the phone and the computer draw exactly the tree. The phone's top level holds my page
// and category rows only, no switches; every category opens its page and goes back (the Back button and iOS's swipe
// from the left edge). The lists of what the old pages showed (taken from the pages before the tree, 2026-12-03) must
// all still be reachable, each from exactly one category.

import 'package:antenna_desktop/host/binaries.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/push_host.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/phone/phone_settings.dart';
import 'package:antenna_desktop/ui/settings/settings_page.dart';
import 'package:antenna_desktop/ui/settings/settings_tree.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_touch_id.dart';
import '../support/fixtures.dart';

/// What the phone's Settings showed before the tree: the key of every setting's control or row (pinOn: false). A key
/// that is now a category row is mapped to it.
const _oldPhone = [
  'settings-username', 'touchid-card', 'pin-use', 'phone-lock', 'read-receipts', 'phone-notify-preview',
  'phone-mailbox-switch', 'phone-media-original-switch', 'error-reports', 'phone-text-size', 'phone-font', 'tour-show',
  'phone-about', //
];

/// The rows that replace pin-use once a PIN is set.
const _oldPhonePinOn = ['pin-change', 'pin-password', 'pin-switch-password'];

/// Old phone rows that are category rows now: Add a contact is Invite friends.
const _oldPhoneRows = {'phone-settings-add': 'settings-invite'};

/// What the computer's Settings showed before the tree, section by section.
const _oldDesktop = [
  'profile-card', 'username-card', 'theme-system', 'lang-menu', 'interface-card', 'mailbox-card', 'lan-switch',
  'touchid-card', 'help-keys', 'role-preset', 'settings-open-agents', 'check-panel', 'cli-button', 'updates-card',
  'tour-show', //
];

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => true;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// A phone with everything a core can offer: contacts, a PIN, Face ID, read receipts, notification previews.
Future<AppModel> _phone(WidgetTester t, {bool pinOn = false}) async {
  final d = FakeDaemon(contacts: [], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion
    ..pinAvailable = true
    ..pinOn = pinOn
    ..readReceiptsOn = true
    ..username = const UsernameInfo(name: 'amigo1', state: 'shown');
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow,
      touchId: FakeTouchId())
    ..phone = true;
  await m.connect();
  await m.refreshReadReceipts();
  m.notifyPreview = NotifyPreview.content;
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: Appearance()..markTourSeen(), home: PhoneHome(platform: _Platform())));
  await _settle(t);
  await t.tap(find.byKey(const Key('phone-tab-settings')));
  await _settle(t);
  return m;
}

/// The computer's window on Settings, with everything its daemon offers.
Future<AppModel> _desktop(WidgetTester t) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
    ..protoVersion = contactsVersion
    ..readReceiptsOn = true;
  final m = AppModel(
    connector: (_) => d,
    socketPath: d.socketPath,
    live: false,
    clock: () => fixedNow,
    binaries: const CoreBinaries(daemon: '/opt/antenna/antennad', cli: '/opt/antenna/antenna', bundled: true),
    defaultSocket: d.socketPath,
    touchId: FakeTouchId(),
  );
  await m.connect();
  await m.refreshReadReceipts();
  t.view.physicalSize = const Size(1440, 3000);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: Appearance(initial: ThemeChoice.light)));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(find.byKey(const Key('nav-settings')));
  await _settle(t);
  return m;
}

BuildContext _ctx(WidgetTester t, Type at) => t.element(find.byType(at));

Finder _top() => find.byType(PhoneSettings);

/// The phone's category pages: for each category id, what [probe] finds on its page.
Future<Map<String, T>> _eachPhonePage<T>(WidgetTester t, T Function() probe) async {
  final out = <String, T>{};
  final cats = settingsCategoriesFor(_ctx(t, PhoneSettings), SettingsSurface.phone).where((c) => c.open == null);
  for (final c in cats) {
    await t.ensureVisible(find.byKey(c.rowKey));
    await t.pump();
    await t.tap(find.byKey(c.rowKey));
    await _settle(t);
    expect(find.byKey(ValueKey('settings-page-${c.id}')), findsOneWidget, reason: c.id);
    out[c.id] = probe();
    await t.tap(find.byType(BackButton));
    await _settle(t);
  }
  return out;
}

/// The computer's categories: for each, what [probe] finds on its side of the page.
Future<Map<String, T>> _eachDesktopPage<T>(WidgetTester t, T Function() probe) async {
  final out = <String, T>{};
  for (final c in settingsCategoriesFor(_ctx(t, SettingsPage), SettingsSurface.desktop)) {
    await t.tap(find.byKey(c.rowKey));
    await _settle(t);
    out[c.id] = probe();
  }
  return out;
}

/// Every `setting-<id>` item drawn now.
Set<String> _itemsOnScreen() => {
      for (final e in find.byWidgetPredicate((w) => w.key is ValueKey<String>).evaluate())
        if ((e.widget.key! as ValueKey<String>).value case final k when k.startsWith('setting-')) k.substring(8),
    };

Set<String> _present(List<String> keys) => {for (final k in keys) if (find.byKey(Key(k)).evaluate().isNotEmpty) k};

/// Each key → the categories it was found in.
Map<String, List<String>> _where(Map<String, Set<String>> pages, List<String> keys) => {
      for (final k in keys) k: [for (final MapEntry(:key, :value) in pages.entries) if (value.contains(k)) key],
    };

void main() {
  group('the registry', () {
    test('ids are unique; every item is on a surface and under one category; every category has items or an action',
        () {
      final cats = <String>{};
      final items = <String, String>{};
      for (final c in settingsTree) {
        expect(cats.add(c.id), isTrue, reason: 'category ${c.id} once');
        expect(c.items.isNotEmpty || c.open != null, isTrue, reason: '${c.id}: nothing in it');
        for (final i in c.items) {
          expect(items.containsKey(i.id), isFalse, reason: '${i.id} is in ${items[i.id]} and in ${c.id}');
          items[i.id] = c.id;
          expect(i.phone != null || i.desktop != null, isTrue, reason: '${i.id} is on no surface');
        }
      }
      // Android's background connection is drawn only with the Android side attached (android_phone_test.dart)
      expect(items['stay-connected'], 'network');
    });

    test('every category and item has its name and search words in English and Russian', () {
      for (final l in [l10nFor('en'), l10nFor('ru')]) {
        for (final c in settingsTree) {
          expect(c.label(l), isNotEmpty, reason: c.id);
          for (final i in c.items) {
            expect(i.words(l).where((w) => w.trim().isNotEmpty), isNotEmpty, reason: i.id);
          }
        }
      }
    });
  });

  group('the phone', () {
    for (final pinOn in [false, true]) {
      // Negative control (seen failing): the read receipts card also placed by hand on the Privacy and Help pages
      testWidgets('every setting the old page showed is on exactly one category page (PIN ${pinOn ? 'on' : 'off'})',
          (t) async {
        await _phone(t, pinOn: pinOn);
        final keys = [
          for (final k in _oldPhone) if (k != 'pin-use' || !pinOn) k,
          if (pinOn) ..._oldPhonePinOn,
        ];
        expect(_present(keys), isEmpty, reason: 'nothing of them is left on the top level');
        final where = _where(await _eachPhonePage(t, () => _present(keys)), keys);
        for (final MapEntry(:key, :value) in where.entries) {
          expect(value, hasLength(1), reason: '$key is on $value');
        }
        for (final MapEntry(:key, :value) in _oldPhoneRows.entries) {
          expect(find.byKey(Key(value)), findsOneWidget, reason: '$key is the row $value now');
        }
      });
    }

    // Negative control (seen failing): a Switch added to the top level next to the category rows
    testWidgets('the top level is my page and category rows only: no switches, choices or sliders', (t) async {
      await _phone(t);
      final controls = find.descendant(
          of: _top(),
          matching: find.byWidgetPredicate((w) => switch (w) {
                Switch() || SegmentedButton() || Slider() || DropdownButton() || Checkbox() || Radio() => true,
                _ => false,
              }));
      expect(controls, findsNothing, reason: 'a control at the top level');
      final cats = settingsCategoriesFor(_ctx(t, PhoneSettings), SettingsSurface.phone);
      expect([for (final c in cats) c.id],
          ['profile', 'appearance', 'chats', 'notifications', 'privacy', 'network', 'help', 'invite']);
      for (final c in cats) {
        expect(find.byKey(c.rowKey), findsOneWidget, reason: c.id);
        expect(t.getSize(find.byKey(c.rowKey)).height, greaterThanOrEqualTo(44), reason: c.id);
      }
      expect(_itemsOnScreen(), isEmpty, reason: 'no setting on the top level');
      expect(find.text(en.settingsCatPrivacy), findsOneWidget);
    });

    testWidgets('a category with nothing in it is not shown (no empty pages)', (t) async {
      final m = await _phone(t);
      m.notifyPreview = null;
      m.safeNotify();
      await _settle(t);
      expect(find.byKey(const Key('settings-notifications')), findsNothing);
      expect(find.byKey(const Key('settings-privacy')), findsOneWidget, reason: 'still has the lock');
    });

    testWidgets('every category opens with its title and Back top left returns to Settings', (t) async {
      await _phone(t);
      final titles = await _eachPhonePage(t, () {
        final back = t.getRect(find.byType(BackButton));
        expect((back.left < 64, back.top < 120), (true, true), reason: 'Back top left');
        return find.byType(AppBar).evaluate().length;
      });
      expect(titles.keys, containsAll(['profile', 'appearance', 'privacy', 'help']));
      expect(find.byKey(const Key('phone-settings-back')), findsOneWidget, reason: 'back on Settings');
      // The action row: Invite friends opens Add a contact, and Back returns
      await t.ensureVisible(find.byKey(const Key('settings-invite')));
      await t.pump();
      await t.tap(find.byKey(const Key('settings-invite')));
      await _settle(t);
      expect(find.byKey(const Key('add-contact-page')), findsOneWidget);
      await t.tap(find.byType(BackButton));
      await _settle(t);
      expect(find.byKey(const Key('add-contact-page')), findsNothing);
    });

    testWidgets('iOS: the swipe from the left edge closes a category page', (t) async {
      await _phone(t);
      for (final id in ['appearance', 'privacy', 'help']) {
        await t.ensureVisible(find.byKey(Key('settings-$id')));
        await t.pump();
        await t.tap(find.byKey(Key('settings-$id')));
        await _settle(t);
        expect(find.byKey(Key('settings-page-$id')), findsOneWidget);
        final g = await t.startGesture(const Offset(4, 420));
        for (var i = 0; i < 10; i++) {
          await g.moveBy(const Offset(30, 0));
          await t.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await _settle(t);
        expect(find.byKey(Key('settings-page-$id')), findsNothing, reason: '$id: swiped back');
        expect(find.byKey(const Key('phone-settings-back')), findsOneWidget);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('the tour started from Help closes the page and runs over the chat list', (t) async {
      await _phone(t);
      await t.ensureVisible(find.byKey(const Key('settings-help')));
      await t.pump();
      await t.tap(find.byKey(const Key('settings-help')));
      await _settle(t);
      await t.tap(find.byKey(const Key('tour-show')));
      await _settle(t);
      expect(find.byKey(const Key('settings-page-help')), findsNothing);
      expect(find.byKey(const Key('tour-chats')), findsOneWidget);
    });

    testWidgets('Appearance: the theme and the language, the same settings as the computer', (t) async {
      await _phone(t);
      await t.tap(find.byKey(const Key('settings-appearance')));
      await _settle(t);
      await t.tap(find.byKey(const Key('theme-dark')));
      await _settle(t);
      final look = AppearanceScope.maybeOf(_ctx(t, SettingsCategoryPage))!;
      expect(look.choice, ThemeChoice.dark);
      await t.tap(find.byKey(const Key('lang-menu')));
      await _settle(t);
      await t.tap(find.byKey(const Key('lang-ru')));
      await _settle(t);
      expect(look.lang, LangChoice.ru);
      expect(find.byKey(const Key('lang-page')), findsNothing, reason: 'a choice goes back');
      expect(find.text(ru.settingsAppearance), findsOneWidget, reason: 'the page speaks Russian now');
    });
  });

  group('the computer', () {
    // Negative control (seen failing): the Touch ID card also placed by hand on Profile
    testWidgets('every setting the old sections showed is in exactly one category', (t) async {
      await _desktop(t);
      final where = _where(await _eachDesktopPage(t, () => _present(_oldDesktop)), _oldDesktop);
      for (final MapEntry(:key, :value) in where.entries) {
        expect(value, hasLength(1), reason: '$key is on $value');
      }
    });
  });

  // Negative control (seen failing): the phone's Help page drawing a card the tree does not list
  testWidgets('the phone and the computer draw exactly the tree, the shared settings under the same category',
      (t) async {
    await _phone(t);
    final phoneTree = {
      for (final c in settingsCategoriesFor(_ctx(t, PhoneSettings), SettingsSurface.phone))
        c.id: {for (final i in c.shownItems(_ctx(t, PhoneSettings), SettingsSurface.phone)) i.id},
    }..removeWhere((_, v) => v.isEmpty);
    final phoneDrawn = await _eachPhonePage(t, _itemsOnScreen);
    expect(phoneDrawn, phoneTree);

    await _desktop(t);
    final deskTree = {
      for (final c in settingsCategoriesFor(_ctx(t, SettingsPage), SettingsSurface.desktop))
        c.id: {for (final i in c.shownItems(_ctx(t, SettingsPage), SettingsSurface.desktop)) i.id},
    };
    final deskDrawn = await _eachDesktopPage(t, _itemsOnScreen);
    expect(deskDrawn, deskTree);

    // The settings both have are in the same category on both
    final shared = <String>{};
    for (final MapEntry(key: cat, value: ids) in phoneDrawn.entries) {
      for (final id in ids) {
        if (deskDrawn[cat]?.contains(id) ?? false) shared.add(id);
        final elsewhere = [for (final e in deskDrawn.entries) if (e.key != cat && e.value.contains(id)) e.key];
        expect(elsewhere, isEmpty, reason: '$id: $cat on the phone, $elsewhere on the computer');
      }
    }
    expect(shared, containsAll(['username', 'theme', 'language', 'read-receipts', 'security', 'mailbox', 'tour',
        'error-reports']));
  });
}

final en = l10nFor('en');
final ru = l10nFor('ru');
