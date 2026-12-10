// SPDX-License-Identifier: AGPL-3.0-only
// Settings → Text size and Font on the phone (D-194): the rows open their pages; the size follows the system's
// (Dynamic Type) until the slider moves, the preview follows the slider while it moves and the chat takes the size
// when it is let go, "Use system size" goes back; the font choice changes the chat's text and the interface, codes keep
// the monospaced font, and a computer keeps Plex; both choices survive a restart.

import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/theme/x_theme.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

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

Finder _key(String k) => find.byKey(Key(k));

/// The phone app on its Settings tab.
Future<Appearance> _phone(WidgetTester t, {Appearance? look, bool phone = true}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = phone;
  await m.connect();
  final a = look ?? (Appearance()..markTourSeen());
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(XApp(model: m, appearance: a, home: PhoneHome(platform: _Platform())));
  await _settle(t);
  await t.tap(_key('phone-tab-settings'));
  await _settle(t);
  return a;
}

Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

/// Opens a row of Settings → Appearance, opening the category first.
Future<void> _openRow(WidgetTester t, String key) async {
  if (_key('settings-page-appearance').evaluate().isEmpty) await openSettingsCategory(t, 'appearance');
  await t.ensureVisible(_key(key));
  await _settle(t);
  await t.tap(_key(key));
  await _settle(t);
}

/// Back from a page to Settings (past Appearance), then into Jordan's chat.
Future<void> _toChat(WidgetTester t) async {
  await t.pageBack();
  await _settle(t);
  if (_key('settings-page-appearance').evaluate().isNotEmpty) {
    await t.pageBack();
    await _settle(t);
  }
  await t.tap(_key('phone-tab-chats'));
  await _settle(t);
  await t.tap(_key('contact-${jordan.label}'));
  await _settle(t);
}

RenderParagraph _paragraph(WidgetTester t, Finder f) =>
    t.renderObject<RenderParagraph>(find.descendant(of: f, matching: find.byType(RichText), matchRoot: true).first);

/// The size Body (14 in the type scale) is drawn at in [f].
double _body(WidgetTester t, Finder f) => _paragraph(t, f).textScaler.scale(XType.body);

String? _family(WidgetTester t, Finder f) => (_paragraph(t, f).text as TextSpan).style?.fontFamily;

Finder get _chatText => find.text('Thanks!');
Finder get _previewIn => _key('text-look-in-text');

void main() {
  testWidgets('the Text size row opens the page; by default it follows the system: switch on, slider at its size',
      (t) async {
    t.platformDispatcher.textScaleFactorTestValue = 19 / 17;
    final look = await _phone(t);
    await openSettingsCategory(t, 'appearance');
    expect(find.descendant(of: _key('phone-text-size'), matching: find.text('System')), findsOneWidget);
    await _openRow(t, 'phone-text-size');
    expect(_key('text-size-page'), findsOneWidget);
    expect(t.widget<Switch>(_key('text-size-system')).value, isTrue);
    expect(t.widget<Slider>(_key('text-size-slider')).value, 4, reason: "the system's xL, Body 19");
    expect(_body(t, _previewIn), closeTo(19, 0.01));
    expect(look.textStep, isNull);
    expect(find.text('Hi! This is how messages will look.'), findsOneWidget);
  });

  testWidgets('the slider: the preview follows it while it moves, the chat takes the size when let go', (t) async {
    final look = await _phone(t);
    await _openRow(t, 'phone-text-size');
    final label = find.text('Use system size');
    expect(_body(t, _previewIn), closeTo(17, 0.01));
    final slider = t.getRect(_key('text-size-slider'));
    final g = await t.startGesture(slider.center);
    await g.moveBy(Offset(slider.width * 0.45, 0));
    await t.pump();
    expect(_body(t, _previewIn), greaterThan(20), reason: 'the preview grows under the finger');
    expect(_body(t, label), closeTo(17, 0.01), reason: 'the page itself stays put until let go');
    expect(look.textStep, isNull);
    await g.up();
    await _settle(t);
    final step = look.textStep!;
    expect(step, greaterThan(3));
    final size = 17 * textSizeSteps[step];
    expect(_body(t, label), closeTo(size, 0.01), reason: 'the whole app takes it');
    expect(t.widget<Switch>(_key('text-size-system')).value, isFalse, reason: 'moving the slider is a choice');
    await _toChat(t);
    expect(_body(t, _chatText), closeTo(size, 0.01));
  });

  testWidgets('a chosen size reaches the chat list, the bubbles and the composer, as it was when the app started',
      (t) async {
    // A size kept from the last run, with the system at its default: the size the person chose, not the system's
    await _phone(t, look: Appearance(textStep: 5)..markTourSeen());
    const size = 21.0;
    await t.tap(_key('phone-tab-chats'));
    await _settle(t);
    expect(_body(t, find.descendant(of: _key('contact-${jordan.label}'), matching: find.text(jordan.label))),
        closeTo(size, 0.01), reason: 'the list rows');
    await t.tap(_key('contact-${jordan.label}'));
    await _settle(t);
    expect(_body(t, _chatText), closeTo(size, 0.01), reason: 'the bubbles');
    final field = t.state<EditableTextState>(find.descendant(of: _key('composer'), matching: find.byType(EditableText)));
    expect(field.renderEditable.textScaler.scale(XType.body), closeTo(size, 0.01), reason: 'the composer');
  });

  testWidgets('the smallest step makes the chat smaller than the default', (t) async {
    final look = await _phone(t);
    await _openRow(t, 'phone-text-size');
    final slider = t.getRect(_key('text-size-slider'));
    await t.tapAt(slider.centerLeft + const Offset(4, 0));
    await _settle(t);
    expect(look.textStep, 0);
    expect(find.descendant(of: _key('text-size-page'), matching: find.byType(Slider)), findsOneWidget);
    await _toChat(t);
    expect(_body(t, _chatText), closeTo(14, 0.01), reason: "iOS's Extra Small Body");
  });

  testWidgets('"Use system size" on follows the system scale; off, the chosen size ignores it', (t) async {
    t.platformDispatcher.textScaleFactorTestValue = 1.3;
    final look = await _phone(t);
    await _openRow(t, 'phone-text-size');
    await t.tap(_key('text-size-system'));
    await _settle(t);
    expect(look.textStep, nearestTextStep(1.3), reason: 'off keeps the size the system gave');
    expect(find.descendant(of: _key('text-size-page'), matching: find.byType(Slider)), findsOneWidget);
    look.textStep = 3;
    await _settle(t);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    await _settle(t);
    expect(_body(t, _previewIn), closeTo(17, 0.01), reason: 'a chosen size stands in for the system\'s');
    await t.tap(_key('text-size-system'));
    await _settle(t);
    expect(look.textStep, isNull);
    expect(_body(t, _previewIn), closeTo(17 * 2, 0.01), reason: 'back on the system: Dynamic Type again');
    await _toChat(t);
    expect(_body(t, _chatText), closeTo(17 * 2, 0.01));
  });

  testWidgets('the Font row opens the list; Lora changes the chat text, codes stay monospaced', (t) async {
    final look = await _phone(t);
    await openSettingsCategory(t, 'appearance');
    expect(find.descendant(of: _key('phone-font'), matching: find.text('System')), findsOneWidget);
    await _openRow(t, 'phone-font');
    expect(_key('font-page'), findsOneWidget);
    expect(find.descendant(of: _key('font-system'), matching: _key('font-chosen')), findsOneWidget);
    // Each name in its own face
    expect(_family(t, _key('font-lora-name')), 'Lora');
    expect(_family(t, _key('font-nunito-name')), 'Nunito');
    expect(_family(t, _key('font-plex-name')), XFonts.plex);
    await t.tap(_key('font-lora'));
    await _settle(t);
    expect(look.font, FontChoice.lora);
    expect(find.descendant(of: _key('font-lora'), matching: _key('font-chosen')), findsOneWidget);
    expect(_family(t, _previewIn), 'Lora', reason: 'the preview shows it at once');
    expect(XText.mono.fontFamily, XFonts.mono);
    await _toChat(t);
    expect(_family(t, _chatText), 'Lora');
    expect(_family(t, find.byKey(const Key('chat-header-title'))), 'Lora', reason: 'the interface too');
  });

  testWidgets("by default an iPhone's text is the system's own font", (t) async {
    await _phone(t);
    await _toChatFromSettings(t);
    expect(_family(t, _chatText), 'CupertinoSystemText');
    expect(_family(t, find.byKey(const Key('chat-header-title'))), 'CupertinoSystemText');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a computer keeps Plex and the system size whatever the settings file says', (t) async {
    final look = Appearance(font: FontChoice.nunito, textStep: 6)..markTourSeen();
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    t.view.physicalSize = const Size(1280, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, appearance: look));
    await _settle(t);
    expect(XFonts.sans, XFonts.plex);
    expect(MediaQuery.textScalerOf(t.element(find.byType(Scaffold).first)).scale(14), 14);
  });

  testWidgets('both choices survive a restart; a broken value reads as the default', (t) async {
    final dir = Directory.systemTemp.createTempSync('text-look-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = AppearanceStore('${dir.path}/window.json');
    final look = await _phone(t, look: Appearance.load(store)..markTourSeen());
    await _openRow(t, 'phone-text-size');
    final slider = t.getRect(_key('text-size-slider'));
    await t.tapAt(slider.centerRight - const Offset(4, 0));
    await _settle(t);
    await t.pageBack();
    await _settle(t);
    await _openRow(t, 'phone-font');
    await t.tap(_key('font-nunito'));
    await _settle(t);
    expect((look.textStep, look.font), (6, FontChoice.nunito));
    final again = Appearance.load(store);
    expect((again.textStep, again.font), (6, FontChoice.nunito));
    final j = json.decode(File(store.path).readAsStringSync()) as Map<String, Object?>;
    expect((j['text_step'], j['font']), (6, 'nunito'));
    File(store.path).writeAsStringSync(json.encode({...j, 'text_step': 99, 'font': 'comic'}));
    final broken = Appearance.load(store);
    expect((broken.textStep, broken.font), (null, FontChoice.system));
    // Back to the system's: nothing about either is written
    again
      ..textStep = null
      ..font = FontChoice.system;
    final clean = json.decode(File(store.path).readAsStringSync()) as Map<String, Object?>;
    expect(clean.containsKey('text_step') || clean.containsKey('font'), isFalse);
  });

  test("the steps are iOS's Body sizes over 17, the default in the middle", () {
    expect([for (final s in textSizeSteps) (s * 17).round()], [14, 15, 16, 17, 19, 21, 23]);
    expect(nearestTextStep(1), 3);
    expect(nearestTextStep(3.1), 6, reason: 'an accessibility size sits at the end');
    expect(nearestTextStep(0.5), 0);
  });
}

/// From Settings into Jordan's chat.
Future<void> _toChatFromSettings(WidgetTester t) async {
  await t.tap(_key('phone-tab-chats'));
  await _settle(t);
  await t.tap(_key('contact-${jordan.label}'));
  await _settle(t);
}
