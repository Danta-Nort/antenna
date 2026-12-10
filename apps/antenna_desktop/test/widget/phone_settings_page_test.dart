// SPDX-License-Identifier: AGPL-3.0-only
// The phone's Settings as designed on 2026-12-01: my page on top (the round photo, my name large, my
// @name in grey), the photo stretching into the big picture when the page is pulled (and, with a picture, staying big
// as Telegram's does until the page is scrolled up) and folding into a bar when it is scrolled, a pull past the big
// picture reading everything again; the QR button top right opening the QR sheet with Share and Scan; the categories
// in grouped cards (each page: settings_tree_test.dart). And the QR card: level H at the smallest version from 4, a
// quiet zone, a hole that clears a small share of the modules and never the eyes, a glow that rests with Reduce
// Motion. With LIVE_QR_OUT set, the cards are written as PNG files there, for decoding with real scanners.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:antenna_desktop/host/contact_share.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/theme/x_theme.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/phone/settings_header.dart';
import 'package:antenna_desktop/ui/widgets/live_qr.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr/qr.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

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

final class _Scanner implements QrScanner {
  int scans = 0;
  @override
  Future<bool> available() async => true;
  @override
  Future<String?> scan({String prompt = ''}) async {
    scans++;
    return null;
  }
}

Future<(AppModel, FakeDaemon)> _phone(WidgetTester t, {String? name = 'Mia Chen', bool picture = false}) async {
  final d = FakeDaemon(contacts: [], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion
    ..username = const UsernameInfo(name: 'amigo1', state: 'shown')
    ..pictureList = [if (picture) const PictureEntry(drawn: 'set1/fox')];
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  final look = Appearance()..markTourSeen();
  if (name != null) look.setProfile(name: name, username: 'amigo1');
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, appearance: look, home: PhoneHome(platform: _Platform())));
  await _settle(t);
  await t.tap(find.byKey(const Key('phone-tab-settings')));
  await _settle(t);
  return (m, d);
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// A pull down from the middle of the page, [steps] moves of 20, then let go and settle.
Future<void> _pull(WidgetTester t, int steps) async {
  final g = await t.startGesture(t.getCenter(_list));
  for (var i = 0; i < steps; i++) {
    await g.moveBy(const Offset(0, 20));
    await t.pump(const Duration(milliseconds: 16));
  }
  await g.up();
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(seconds: 1));
  }
}

int _count(FakeDaemon d, String cmd) => d.calls.where((c) => c == cmd).length;

/// The photo's box on screen.
Rect _photo(WidgetTester t) => t.getRect(find.byType(MePhoto));

Finder get _list => find.byKey(const Key('phone-settings-pull'));

void main() {
  testWidgets('my page: the round photo, my name large, my @name in grey under it, the QR button top right', (t) async {
    await _phone(t);
    expect(t.widget<Text>(find.byKey(const Key('phone-profile-name'))).data, 'Mia Chen');
    expect(t.widget<Text>(find.byKey(const Key('phone-profile-username'))).data, '@amigo1');
    final photo = _photo(t);
    expect(photo.width, meHeaderPhoto);
    expect(photo.center.dx, closeTo(195, 1), reason: 'centred');
    final name = t.getRect(find.byKey(const Key('phone-profile-name')));
    final at = t.getRect(find.byKey(const Key('phone-profile-username')));
    expect(name.top, greaterThan(photo.bottom), reason: 'the name under the photo');
    expect(at.top, greaterThanOrEqualTo(name.bottom), reason: 'the @name under the name');
    expect(name.height, greaterThan(at.height * 1.5), reason: 'the name is the large line');
    final qr = t.getRect(find.byKey(const Key('settings-my-qr')));
    expect(qr.right, greaterThan(370), reason: 'at the right');
    expect(qr.top, lessThan(140), reason: 'at the top');
    expect(qr.width, greaterThanOrEqualTo(44), reason: "Apple's tap target");
  });

  testWidgets('without a name the @name is the title; with neither, "Profile"', (t) async {
    await _phone(t, name: null);
    expect(t.widget<Text>(find.byKey(const Key('phone-profile-name'))).data, '@amigo1');
    expect(find.byKey(const Key('phone-profile-username')), findsNothing, reason: 'not twice');
  });

  testWidgets('pulled down, the photo grows into the picture over the whole header; let go, it is round again',
      (t) async {
    await _phone(t);
    final g = await t.startGesture(t.getCenter(_list));
    for (var i = 0; i < 20; i++) {
      await g.moveBy(const Offset(0, 20));
      await t.pump(const Duration(milliseconds: 16));
    }
    final big = _photo(t);
    expect(big.width, 390, reason: 'the whole width');
    expect(big.height, greaterThan(meHeaderPhoto * 2), reason: 'and taller than the header was');
    await g.up();
    await _settle(t);
    expect(_photo(t).width, meHeaderPhoto, reason: 'back in its circle');
  });

  // Negative control (seen failing): with the picture never kept (`_canKeep` false) it springs back on let go
  testWidgets('with a picture, a pull keeps it big, as tall as the screen is wide; scrolled up, it is round again',
      (t) async {
    await _phone(t, picture: true);
    expect(find.byKey(const Key('me-photo-set1/fox')), findsOneWidget);
    await _pull(t, 14);
    final big = _photo(t);
    expect((big.width, big.height), (390, 390), reason: "Telegram's square, held after the finger is gone");
    expect(t.widget<Text>(find.byKey(const Key('phone-profile-name'))).style?.color, Colors.white,
        reason: 'the name over the picture');
    final name = t.getRect(find.byKey(const Key('phone-profile-name')));
    expect(name.left, closeTo(big.left + 20, 1), reason: 'at its left');
    expect(name.bottom, inInclusiveRange(big.bottom - 64, big.bottom - 20), reason: 'near its bottom');
    await t.drag(_list, const Offset(0, -60));
    await _settle(t);
    expect(_photo(t).width, lessThan(meHeaderPhoto + 1), reason: 'back in its circle, then folding');
    await t.drag(_list, const Offset(0, 100));
    await _settle(t);
    expect(_photo(t).width, meHeaderPhoto, reason: 'back at the top it is round until pulled again');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('the pull that keeps the picture big does not also read everything; the next pull past it does',
      (t) async {
    final (_, d) = await _phone(t, picture: true);
    final before = _count(d, 'username_get');
    await _pull(t, 20);
    expect(_photo(t).height, 390);
    expect(_count(d, 'username_get'), before, reason: 'one pull, one thing');
    await _pull(t, 20);
    expect(_count(d, 'username_get'), greaterThan(before));
    expect(_photo(t).height, 390, reason: 'still big after the reading');
  });

  testWidgets('scrolled up, the header folds into a bar that stays: the photo small at the left', (t) async {
    await _phone(t);
    final top = t.getRect(find.byKey(const Key('phone-profile'))).top;
    await t.drag(_list, const Offset(0, -600));
    await _settle(t);
    final photo = _photo(t);
    expect(photo.width, 40);
    expect(photo.left, 16);
    expect(t.getRect(find.byKey(const Key('phone-profile'))).top, top, reason: 'pinned at the top');
    expect(t.getRect(find.byKey(const Key('phone-profile-name'))).left, greaterThan(photo.right),
        reason: 'the name next to the photo');
    expect(find.byKey(const Key('settings-my-qr')).hitTestable(), findsOneWidget, reason: 'QR stays reachable');
  });

  testWidgets('a pull past the big picture reads everything again; a short one only stretches', (t) async {
    final (_, d) = await _phone(t);
    final before = _count(d, 'username_get');
    final g = await t.startGesture(t.getCenter(_list));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(0, 20));
      await t.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await _settle(t);
    expect(_count(d, 'username_get'), before, reason: 'a short pull only stretches');
    await t.fling(_list, const Offset(0, 500), 1000);
    await t.pump();
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(_count(d, 'username_get'), greaterThan(before));
    expect(find.byKey(const Key('phone-settings-refreshing')), findsNothing, reason: 'the spinner ended');
  });

  testWidgets('the QR button opens the QR sheet with Share and Scan; ✕ closes it', (t) async {
    QrScanner.instance = _Scanner();
    addTearDown(() => QrScanner.instance = null);
    final (_, d) = await _phone(t);
    await t.tap(find.byKey(const Key('settings-my-qr')));
    await _settle(t);
    expect(find.byKey(const Key('my-qr-sheet')), findsOneWidget);
    // The code is an owner command: the password once for this opening
    await t.enterText(find.byKey(const Key('owner-password')), d.password);
    await t.tap(find.byKey(const Key('password-ok')));
    await _settle(t);
    expect(find.byType(LiveQrCard), findsOneWidget);
    expect(t.widget<Text>(find.byKey(const Key('my-qr-username'))).data, '@amigo1');
    expect(find.byKey(const Key('my-qr-share')), findsOneWidget);
    expect(find.byKey(const Key('my-qr-scan')), findsOneWidget);
    final card = t.getRect(find.byKey(const Key('my-qr-glow')));
    expect(t.getRect(find.byKey(const Key('my-qr-share'))).top, greaterThan(card.bottom), reason: 'under the code');
    await t.tap(find.byKey(const Key('sheet-close')));
    await _settle(t);
    expect(find.byKey(const Key('my-qr-sheet')), findsNothing);
  });

  testWidgets('the QR sheet has the grabber and goes down with a swipe', (t) async {
    final (_, d) = await _phone(t);
    await t.tap(find.byKey(const Key('settings-my-qr')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('owner-password')), d.password);
    await t.tap(find.byKey(const Key('password-ok')));
    await _settle(t);
    final grabber = t.getRect(find.byKey(const Key('my-qr-grabber')));
    expect((grabber.width, grabber.height), (36, 5));
    expect(grabber.center.dx, closeTo(195, 1), reason: 'centred at the top');
    await t.fling(find.byKey(const Key('my-qr-grabber')), const Offset(0, 500), 1500);
    await _settle(t);
    expect(find.byKey(const Key('my-qr-sheet')), findsNothing);
  });

  testWidgets('a tap on my page opens the profile editor as a page: Cancel top left, Save top right, the picture large',
      (t) async {
    await _phone(t);
    await t.tap(find.byKey(const Key('phone-profile-name')));
    await _settle(t);
    final page = t.getRect(find.byKey(const Key('profile-edit')));
    expect((page.width, page.height), (390, 844), reason: 'the whole screen, not a dialog in the middle');
    expect(find.byType(Dialog), findsNothing);
    final cancel = t.getRect(find.byKey(const Key('profile-cancel')));
    final save = t.getRect(find.byKey(const Key('profile-save')));
    expect((cancel.left < 40, save.right > 350), (true, true));
    expect(cancel.top, lessThan(80), reason: 'in the bar at the top');
    expect(save.height, greaterThanOrEqualTo(44), reason: "Apple's tap target");
    expect(t.getSize(find.byKey(const Key('profile-edit-picture'))).width, greaterThanOrEqualTo(112));
    expect(t.widget<TextField>(find.byKey(const Key('profile-name'))).controller!.text, 'Mia Chen');
    // The fields sit in the cards with no box of their own
    final field = t.widget<InputDecorator>(
        find.descendant(of: find.byKey(const Key('profile-name')), matching: find.byType(InputDecorator)));
    expect(field.decoration.filled, isFalse);
    await t.enterText(find.byKey(const Key('profile-name')), 'Mia C.');
    await t.tap(find.byKey(const Key('profile-cancel')));
    await _settle(t);
    expect(find.byKey(const Key('profile-edit')), findsNothing);
    expect(t.widget<Text>(find.byKey(const Key('phone-profile-name'))).data, 'Mia Chen', reason: 'Cancel keeps nothing');
    await t.tap(find.byKey(const Key('phone-profile-name')));
    await _settle(t);
    await t.enterText(find.byKey(const Key('profile-name')), 'Mia C.');
    await t.tap(find.byKey(const Key('profile-save')));
    await _settle(t);
    expect(find.byKey(const Key('profile-edit')), findsNothing);
    expect(t.widget<Text>(find.byKey(const Key('phone-profile-name'))).data, 'Mia C.');
  });

  testWidgets('Settings rows: the categories in grouped cards, every one at least 44 tall; Profile has the @name',
      (t) async {
    await _phone(t);
    for (final k in ['profile', 'appearance', 'chats', 'privacy', 'network', 'help', 'invite']) {
      expect(find.byKey(Key('settings-$k')), findsOneWidget, reason: k);
      expect(t.getSize(find.byKey(Key('settings-$k'))).height, greaterThanOrEqualTo(44), reason: k);
    }
    expect(t.getRect(find.byKey(const Key('settings-appearance'))).top,
        greaterThan(t.getRect(find.byKey(const Key('settings-profile'))).bottom + 16),
        reason: 'Profile in a card of its own, as Signal groups Account');
    await openSettingsCategory(t, 'profile');
    expect(find.descendant(of: find.byKey(const Key('settings-username')), matching: find.text('@amigo1')),
        findsOneWidget);
    for (final (id, keys) in [
      ('privacy', ['phone-lock']),
      ('help', ['tour-show', 'phone-about']),
    ]) {
      await closeSettingsCategory(t);
      await openSettingsCategory(t, id);
      for (final k in keys) {
        expect(t.getSize(find.byKey(Key(k))).height, greaterThanOrEqualTo(44), reason: k);
      }
    }
  });

  group('the QR card', () {
    test('level H at the smallest version from 4 that holds the payload', () {
      String link(int n) => 'https://antennachat.com/u/amigo#${'x' * 80}'.substring(0, n);
      for (final (len, version, modules) in [(20, 4, 33), (44, 5, 37), (55, 6, 41), (58, 6, 41), (60, 7, 45)]) {
        final q = liveQrCode(link(len));
        expect((q.typeNumber, q.moduleCount, q.errorCorrectLevel), (version, modules, QrErrorCorrectLevel.high),
            reason: '$len characters');
      }
      // The short code of a `qr` invite (PROTOCOL §29.9): 78 upper-case characters in segments, version 6
      final short = liveQrCode('HTTPS://ANTENNA.CONTACT/#LJNFUWS2LJNFUWS2LJNFUWS2LI.YPB4HQ6DYPB4HQ6DYPB4HQ6DYM');
      expect((short.typeNumber, short.moduleCount), (6, 41));
    });

    test('the hole clears a small share of the modules and none of the eyes', () {
      for (final n in [33, 41, 45, 57, 69]) {
        var cleared = 0;
        for (var r = 0; r < n; r++) {
          for (var c = 0; c < n; c++) {
            if (!liveQrInHole(r, c, n)) continue;
            cleared++;
            final eye = (r < 8 && c < 8) || (r < 8 && c >= n - 8) || (r >= n - 8 && c < 8);
            expect(eye, isFalse, reason: 'n=$n ($r, $c)');
          }
        }
        expect(cleared / (n * n), lessThan(0.06), reason: 'n=$n: far inside the 30 % level H restores');
        expect(cleared / (n * n), greaterThan(0.02), reason: 'n=$n: room for the mark');
      }
    });

    test('the glow: rests at its middle after the breaths, and Reduce Motion keeps it there', () {
      expect(liveQrGlow(0, 0), 0);
      expect(liveQrGlow(1, 0), closeTo(0.5, 1e-9), reason: 'no jump when the breaths start');
      expect(liveQrGlow(1, 1), closeTo(0.5, 1e-9), reason: 'no jump when they end');
      final mid = [for (var i = 1; i < 100; i++) liveQrGlow(1, i / 100)];
      expect(mid.reduce((a, b) => a > b ? a : b), greaterThan(0.8));
      expect(mid.reduce((a, b) => a < b ? a : b), lessThan(0.2));
    });

    // Negative control (seen failing): without Reduce Motion the same card keeps frames coming for its 31 s
    testWidgets('with Reduce Motion nothing moves; without it the outline draws and the glow breathes', (t) async {
      Future<int> frames({required bool still}) async {
        await t.pumpWidget(MaterialApp(
          theme: buildXTheme(),
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: still),
            child: Center(
                child: LiveQrCard(
                    key: UniqueKey(), data: 'https://antennachat.com/u/amigo#x', width: 280, label: '@amigo')),
          ),
        ));
        return t.pumpAndSettle(const Duration(milliseconds: 100), EnginePhase.sendSemanticsUpdate,
            const Duration(minutes: 1));
      }

      expect(await frames(still: true), lessThan(3));
      expect(await frames(still: false), greaterThan(300), reason: 'the draw and seven breaths: about 33 s');
    });

    testWidgets('renders for the decoders (LIVE_QR_OUT)', (t) async {
      final out = Platform.environment['LIVE_QR_OUT'];
      if (out == null) return;
      const links = {
        'sample55': 'https://antennachat.com/u/amigo#Xk3fQ9pL2vT8mN4bR7sW1z',
        'sample60': 'https://antennachat.com/u/amigo_chen#Xk3fQ9pL2vT8mN4bR7sW1z',
      };
      final invite = 'https://antenna.contact/#${'Xk3fQ9pL2vT8mN4bR7sW1zYc6dE0gH5jK8' * 6}'.substring(0, 177);
      for (final (name, link) in [...links.entries.map((e) => (e.key, e.value)), ('invite177', invite)]) {
        for (final side in [200.0, 240.0, 280.0, 320.0]) {
          final key = GlobalKey();
          t.view.physicalSize = const Size(400, 600);
          t.view.devicePixelRatio = 1;
          await t.pumpWidget(MaterialApp(
            theme: buildXTheme(),
            home: MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: Center(child: RepaintBoundary(key: key, child: LiveQrCard(data: link, width: side, label: '@amigo'))),
            ),
          ));
          await t.pump();
          final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          await t.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: 3);
            final png = await image.toByteData(format: ui.ImageByteFormat.png);
            File('$out/${name}_${side.round()}.png').writeAsBytesSync(png!.buffer.asUint8List());
          });
        }
      }
      t.view.reset();
    });
  });
}
