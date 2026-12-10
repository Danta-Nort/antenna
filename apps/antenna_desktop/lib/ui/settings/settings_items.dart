// SPDX-License-Identifier: AGPL-3.0-only
// The cards of the settings tree (settings_tree.dart) that are the computer's, and the one switch both surfaces share.
// The computer's cards are minimal (reference v3): each setting is one line, its name, a small "?" with the longer
// explanation, and the control.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/appearance.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../cli/cli_dialog.dart';
import '../home/home_screen.dart' show DaemonFacts;
import '../home/tour.dart';
import '../widgets/inset_group.dart';
import '../widgets/popover.dart';
import '../widgets/section_page.dart';
import 'settings_page.dart' show SettingRow;
import 'settings_tree.dart';
import 'touch_id_card.dart';

/// One on/off setting on either surface, from one place: on the phone a row with the system's switch in a card and
/// what it does under the card; on the computer a card with the name, the "?" with the same words, and the switch. The
/// switch has the same key on both.
class SettingSwitch extends StatelessWidget {
  const SettingSwitch({
    super.key,
    required this.id,
    required this.icon,
    required this.label,
    required this.hint,
    required this.switchKey,
    required this.value,
    required this.onChanged,
    this.cardKey,
  });

  /// Names the computer's "?" `help-<id>`.
  final String id;
  final IconData icon;
  final String label;
  final String hint;
  final Key switchKey;
  final bool value;
  final ValueChanged<bool>? onChanged;

  /// The card's key.
  final Key? cardKey;

  @override
  Widget build(BuildContext context) => switch (SettingsHost.surfaceOf(context)) {
        SettingsSurface.phone => InsetGroup(
            key: cardKey,
            footer: Text(hint),
            children: [
              InsetRow(
                icon: icon,
                label: label,
                trailing: Switch.adaptive(key: switchKey, value: value, onChanged: onChanged),
              ),
            ],
          ),
        SettingsSurface.desktop => SectionCard(
            key: cardKey,
            child: SettingRow(
                id: id, title: label, help: hint, control: Switch(key: switchKey, value: value, onChanged: onChanged)),
          ),
      };
}

/// The computer's choice buttons.
ButtonStyle desktopSegmentStyle() => SegmentedButton.styleFrom(
      textStyle: XText.label,
      side: BorderSide(color: XColors.lineStrong),
      selectedBackgroundColor: XColors.accentSoft,
      selectedForegroundColor: XColors.accent,
      foregroundColor: XColors.textDim,
    );

/// A language as a menu or a list names it: "System" in the current language, every language by its own name, so it
/// can be recognized even when the current language cannot be read.
String settingsLangLabel(AppLocalizations l, LangChoice c) =>
    c == LangChoice.system ? l.settingsSystem : l10nFor(c.name).langName;

/// Appearance → Theme on the computer: System, Light, Dark.
class ThemeSetting extends StatelessWidget {
  const ThemeSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    return SectionCard(
      child: SettingRow(
        id: 'appearance',
        title: l.settingsTheme,
        help: l.settingsAppearanceHint,
        control: SegmentedButton<ThemeChoice>(
          showSelectedIcon: false,
          style: desktopSegmentStyle(),
          segments: [
            ButtonSegment(value: ThemeChoice.system, label: Text(l.settingsSystem, key: const Key('theme-system'))),
            ButtonSegment(value: ThemeChoice.light, label: Text(l.settingsThemeLight, key: const Key('theme-light'))),
            ButtonSegment(value: ThemeChoice.dark, label: Text(l.settingsThemeDark, key: const Key('theme-dark'))),
          ],
          selected: {look.choice},
          onSelectionChanged: (s) => look.choice = s.first,
        ),
      ),
    );
  }
}

/// Appearance → Language on the computer: a menu.
class LanguageSetting extends StatelessWidget {
  const LanguageSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    return SectionCard(
      child: SettingRow(
        id: 'language',
        title: l.settingsLanguage,
        help: l.settingsLanguageHint,
        // The button shows the choice without the items' keys, so a test finds one of each.
        control: DropdownButton<LangChoice>(
          key: const Key('lang-menu'),
          value: look.lang,
          underline: Container(height: 1, color: XColors.lineStrong),
          items: [
            for (final c in LangChoice.values)
              DropdownMenuItem(value: c, child: Text(settingsLangLabel(l, c), key: Key('lang-${c.name}'))),
          ],
          selectedItemBuilder: (_) => [
            for (final c in LangChoice.values)
              Align(alignment: Alignment.centerRight, child: Text(settingsLangLabel(l, c))),
          ],
          onChanged: (c) {
            if (c != null) look.lang = c;
          },
        ),
      ),
    );
  }
}

/// Appearance → Interface on the computer: Chat or Code (D-83).
class InterfaceSetting extends StatelessWidget {
  const InterfaceSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    if (look == null) return const SizedBox.shrink();
    return SectionCard(
      key: const Key('interface-card'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SettingRow(
          id: 'interface',
          title: l.settingsInterface,
          help: l.settingsInterfaceHint,
          control: SegmentedButton<InterfaceMode>(
            showSelectedIcon: false,
            style: desktopSegmentStyle(),
            segments: [
              ButtonSegment(value: InterfaceMode.chat, label: Text(l.settingsInterfaceChat, key: const Key('ui-chat'))),
              ButtonSegment(
                value: InterfaceMode.code,
                enabled: !m.codeComing,
                label: Text(l.settingsInterfaceCode, key: const Key('ui-code')),
              ),
            ],
            selected: {m.codeComing ? InterfaceMode.chat : look.ui},
            onSelectionChanged: (s) => look.ui = s.first,
          ),
        ),
        // Windows: Code mode is not built there yet (D-134); said in plain sight, not behind the "?".
        if (m.codeComing) ...[
          const SizedBox(height: 8),
          Text(l.settingsInterfaceCodeComing, key: const Key('ui-code-coming'), style: XText.bodyDim),
        ],
      ]),
    );
  }
}

/// Privacy → Touch ID (D-102) and locking the keys, on the computer.
class DesktopSecuritySettings extends StatelessWidget {
  const DesktopSecuritySettings({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const TouchIdCard(),
      SectionCard(
        child: SettingRow(
          id: 'keys',
          title: l.settingsKeys,
          help: l.settingsKeysHint,
          control: OutlinedButton.icon(
            onPressed: m.lock,
            icon: const Icon(Icons.lock_outline, size: 16),
            label: Text(l.commonLockKeys),
          ),
        ),
      ),
    ]);
  }
}

/// Agents → "Open Agents" on the computer.
class AgentsSetting extends StatelessWidget {
  const AgentsSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final open = SettingsHost.maybeOf(context)?.onOpenAgents;
    return SectionCard(
      child: SettingRow(
        id: 'agents',
        title: l.navAgents,
        help: l.settingsAgentsHint,
        control: open == null
            ? const SizedBox.shrink()
            : OutlinedButton(
                key: const Key('settings-open-agents'),
                onPressed: open,
                child: Text(l.settingsAgentsOpen),
              ),
      ),
    );
  }
}

/// Advanced → the daemon: its facts, Stop, and the terminal command.
class DaemonSetting extends StatelessWidget {
  const DaemonSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    return SectionCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Text('Daemon', style: XText.title),
          const SizedBox(width: 8),
          HelpHint(l.daemonStopNote, id: 'daemon', label: l.settingsMoreAbout('Daemon')),
        ]),
        const SizedBox(height: 8),
        const DaemonFacts(note: false),
        const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: [
          if (m.host != null) OutlinedButton(onPressed: m.stopDaemon, child: Text(l.commonStopDaemon)),
          OutlinedButton.icon(
            key: const Key('cli-button'),
            onPressed: () => showCliDialog(context),
            icon: const Icon(Icons.terminal, size: 16),
            label: Text(l.commonCliCommand),
          ),
        ]),
      ]),
    );
  }
}

/// Help → the first-run tour, any time (D-151), on the computer.
class TourSetting extends StatelessWidget {
  const TourSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return SectionCard(
      child: SettingRow(
        id: 'tour',
        title: l.settingsTourTitle,
        help: l.settingsTourHint,
        control: OutlinedButton.icon(
          key: const Key('tour-show'),
          onPressed: () => TourScope.read(context)?.tour.start(),
          icon: const Icon(Icons.play_circle_outline_rounded, size: 16),
          label: Text(l.settingsTourShow),
        ),
      ),
    );
  }
}
