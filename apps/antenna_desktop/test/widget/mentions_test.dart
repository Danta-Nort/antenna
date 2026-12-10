// SPDX-License-Identifier: AGPL-3.0-only
// An @name in a message opens that person (the owner through Support, 2026-12-01): a contact's chat, or "Add contact"
// with the name filled in; mail addresses and words with @ inside are not mentions; nothing is looked up before a tap.

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/bubble_text.dart';
import 'package:antenna_desktop/ui/chat/mentions.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

List<String> _names(String text) => [for (final m in mentionPattern.allMatches(text)) m[1]!.toLowerCase()];

Future<(AppModel, FakeDaemon)> _model(List<ContactInfo> contacts) async {
  final d = FakeDaemon(contacts: const [], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion;
  d.contactList = contacts;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d);
}

Future<void> _bubble(WidgetTester t, AppModel m, String text) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
      model: m,
      home: Scaffold(
          body: BubbleText(text,
              style: const TextStyle(fontSize: 16), id: 'm1', key: const Key('bubble')))));
  await t.pump();
}

/// Taps the span of [name] in the bubble's rich text.
void _tapMention(WidgetTester t, String name) {
  final rich = t.widget<RichText>(find.descendant(of: find.byKey(const Key('bubble')), matching: find.byType(RichText)));
  var hit = false;
  rich.text.visitChildren((span) {
    if (span is TextSpan && span.text == '@$name' && span.recognizer is TapGestureRecognizer) {
      (span.recognizer! as TapGestureRecognizer).onTap!();
      hit = true;
      return false;
    }
    return true;
  });
  expect(hit, isTrue, reason: 'no tappable @$name');
}

void main() {
  test('what is a mention', () {
    expect(_names('\u043d\u0430\u043f\u0438\u0448\u0438 @Pixel_Bugs, \u043e\u043d\u0430 \u043e\u0442\u0432\u0435\u0442\u0438\u0442'), ['pixel_bugs']);
    expect(_names('mail me at anna@example.com'), isEmpty);
    expect(_names('@abc too short, @leo_park ok'), ['leo_park']);
    expect(_names('(@leo_park)'), ['leo_park']);
  });

  testWidgets('a contact\'s @name opens the chat', (t) async {
    final d0 = FakeDaemon(contacts: const [], history: demoHistory());
    final leo = ContactInfo.fromJson({...d0.v9Contact('Leo Park', 60).raw, 'username': 'leo_park'});
    final (m, _) = await _model([leo, emily]);
    await _bubble(t, m, '\u0441\u043f\u0440\u043e\u0441\u0438 \u0443 @leo_park');
    _tapMention(t, 'leo_park');
    await t.pumpAndSettle();
    expect(m.selectedLinkId, leo.linkId);
  });

  testWidgets('an unknown @name opens Add contact with the name', (t) async {
    final (m, _) = await _model([emily]);
    await _bubble(t, m, '\u044d\u0442\u043e @someone_new');
    _tapMention(t, 'someone_new');
    await t.pumpAndSettle();
    expect(find.byKey(const Key('add-contact-page')), findsOneWidget);
    expect(find.text('someone_new'), findsWidgets);
  });
}
