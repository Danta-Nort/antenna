// SPDX-License-Identifier: AGPL-3.0-only
// Every colour role the Material widgets read comes from the palette (the owner, 2026-12-01: a stray teal pill on the
// phone's Settings tab). Left to Material's base scheme, the containers and tertiary were its teal #03DAC6 and the
// surface tint its purple #6200EE (the lavender over the phone's pages). Light and dark.

import 'package:antenna_desktop/theme/x_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final p in [XPalette.light, XPalette.dark]) {
    test('${p.isDark ? 'dark' : 'light'}: the scheme\'s accent roles are the palette\'s', () {
      final s = buildXTheme(p).colorScheme;
      final roles = {
        'primary': s.primary,
        'secondary': s.secondary,
        'tertiary': s.tertiary,
        'primaryContainer': s.primaryContainer,
        'secondaryContainer': s.secondaryContainer,
        'tertiaryContainer': s.tertiaryContainer,
        'onPrimaryContainer': s.onPrimaryContainer,
        'onSecondaryContainer': s.onSecondaryContainer,
        'onTertiaryContainer': s.onTertiaryContainer,
        'inversePrimary': s.inversePrimary,
      };
      final palette = {p.accent, p.accentFill, p.accentSoft, p.onAccent};
      for (final MapEntry(:key, :value) in roles.entries) {
        expect(palette, contains(value), reason: key);
      }
      expect(s.surfaceTint, Colors.transparent, reason: 'no tint over raised surfaces');
      for (final stray in const [Color(0xFF03DAC6), Color(0xFF6200EE), Color(0xFFBB86FC)]) {
        expect(roles.values, isNot(contains(stray)));
      }
    });
  }
}
