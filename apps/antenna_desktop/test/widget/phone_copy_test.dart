// SPDX-License-Identifier: AGPL-3.0-only
// The phone's own short words where the window's speak of a keyboard and dragging into a window, Face ID's permission
// text for a phone that unlocks with a PIN, and the join note that holds for both kinds of invite.

import 'dart:io';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test("the phone's composer says Attach and Send; the window keeps its hints", () {
    for (final android in [false, true]) {
      final p = phoneLocalizations(const Locale('en'), android: android);
      expect(p.composerAttach, 'Attach');
      expect(p.composerSend, 'Send');
    }
    final ru = phoneLocalizations(const Locale('ru'));
    expect(ru.composerSend, isNot(contains('Enter')));
    final window = l10nFor('en');
    expect(window.composerSend, contains('Enter'));
    expect(window.composerAttach, contains('drag'));
  });

  test('the join note does not promise a request for a code invite; Face ID speaks of the PIN', () {
    final en = l10nFor('en');
    expect(en.phoneJoinNote, contains('code'));
    final plist = File('ios/Runner/Info.plist').readAsStringSync();
    expect(plist, contains('<string>Unlock Antenna with Face ID instead of your PIN.</string>'));
    expect(plist, isNot(contains('password stays with you')));
  });
}
