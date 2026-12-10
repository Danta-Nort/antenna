// SPDX-License-Identifier: AGPL-3.0-only
// Settings → Appearance → Theme and Language on the phone (T-34): the same two settings the computer has, from the same
// appearance store, drawn as iOS draws them. Theme is a choice of three in its card (System, Light, Dark), as Signal's
// Appearance → Theme; Language is a row with the current language that opens a list, each language named in itself,
// with a check mark at the chosen one.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/appearance.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../settings/settings_items.dart' show settingsLangLabel;
import '../widgets/inset_group.dart';

/// Appearance → Theme: System, Light, Dark.
class PhoneThemeSetting extends StatelessWidget {
  const PhoneThemeSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    Widget fit(String text, String key) =>
        FittedBox(fit: BoxFit.scaleDown, child: Text(text, key: Key(key), maxLines: 1));
    return InsetGroup(children: [
      InsetChoice(
        icon: Icons.contrast_rounded,
        label: l.settingsTheme,
        choice: SegmentedButton<ThemeChoice>(
          key: const Key('phone-theme'),
          showSelectedIcon: false,
          style: insetSegmentStyle(),
          segments: [
            ButtonSegment(value: ThemeChoice.system, label: fit(l.settingsSystem, 'theme-system')),
            ButtonSegment(value: ThemeChoice.light, label: fit(l.settingsThemeLight, 'theme-light')),
            ButtonSegment(value: ThemeChoice.dark, label: fit(l.settingsThemeDark, 'theme-dark')),
          ],
          selected: {look.choice},
          onSelectionChanged: (s) => look.choice = s.first,
        ),
      ),
    ]);
  }
}

/// Appearance → Language: the current one at the right; a tap opens the list.
class PhoneLanguageSetting extends StatelessWidget {
  const PhoneLanguageSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    return InsetGroup(children: [
      InsetRow(
        key: const Key('lang-menu'),
        icon: Icons.language_rounded,
        label: l.settingsLanguage,
        value: Text(settingsLangLabel(l, look.lang)),
        onTap: () => Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => const PhoneLanguagePage())),
      ),
    ]);
  }
}

/// The list of languages: "System" first, then every language by its own name; a tap chooses it and goes back.
class PhoneLanguagePage extends StatelessWidget {
  const PhoneLanguagePage({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    return Scaffold(
      key: const Key('lang-page'),
      backgroundColor: insetPageColor,
      appBar: AppBar(backgroundColor: insetPageColor, title: Text(l.settingsLanguage)),
      body: SafeArea(
        top: false,
        child: ListView(padding: const EdgeInsets.only(top: 8, bottom: 24), children: [
          if (look != null)
            InsetGroup(hairlineStart: 16, children: [
              for (final c in LangChoice.values)
                _LanguageRow(
                  key: Key('lang-${c.name}'),
                  label: settingsLangLabel(l, c),
                  chosen: look.lang == c,
                  onTap: () {
                    look.lang = c;
                    Navigator.of(context).maybePop();
                  },
                ),
            ]),
        ]),
      ),
    );
  }
}

/// One language: its name, a check mark when chosen.
class _LanguageRow extends StatelessWidget {
  const _LanguageRow({super.key, required this.label, required this.chosen, required this.onTap});

  final String label;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        selected: chosen,
        button: true,
        child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: insetRowHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(children: [
              Expanded(child: Text(label, style: XText.body.copyWith(color: XColors.text))),
              if (chosen) Icon(Icons.check_rounded, color: XColors.accent),
            ]),
          ),
        ),
      ),
      );
}
