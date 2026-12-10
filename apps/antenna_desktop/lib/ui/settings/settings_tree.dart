// SPDX-License-Identifier: AGPL-3.0-only
// The one settings tree (T-34): every setting of the app is registered here, once, under one category, and both the
// phone and the computer draw their Settings from it. The phone shows my page and then the categories as rows in
// grouped cards, each opening its own page (Signal's iOS Settings is the template); the computer shows the same
// categories in its list on the left and the chosen one's cards on the right (Signal Desktop's). A category exists on a
// screen only while it has a setting there, so there are no empty pages.
//
// The tree: groups (the phone's top-level cards) → categories (a row on the phone, an entry on the left on the
// computer) → items. An item is one card of settings that belong together, with its search words and one builder per
// surface; an item without a builder for a surface is not on that surface (agents run on computers; the store updates
// the phone). A new option is an item here, never a widget placed by hand on one screen (docs/CHECKLIST.md,
// "Settings"); `test/widget/settings_tree_test.dart` checks that every item is reachable from exactly one category
// on both surfaces.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../host/phone_platform.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../phone/android_phone.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../code/agents_detected.dart' show RolePresetCard;
import '../contacts/add_contact.dart';
import '../contacts/username_page.dart';
import '../home/folder_sheets.dart' show FoldersMainSetting;
import '../home/tour.dart';
import '../phone/phone_appearance.dart';
import '../phone/phone_home.dart' show showAddContactSheet;
import '../phone/phone_security.dart';
import '../phone/phone_settings.dart';
import '../phone/text_settings.dart';
import '../pictures/profile_card.dart';
import '../widgets/experimental_tag.dart';
import '../widgets/inset_group.dart';
import '../widgets/section_page.dart';
import 'check_panel.dart';
import 'mailbox_card.dart';
import 'settings_items.dart';
import 'settings_page.dart' show LanCard, UpdatesCard;

/// Where Settings is drawn.
enum SettingsSurface { phone, desktop }

/// What the drawing screen gives the items: which surface it is, and the few things only it has.
class SettingsHost extends InheritedWidget {
  const SettingsHost({super.key, required this.surface, this.platform, this.onOpenAgents, required super.child});

  final SettingsSurface surface;

  /// The phone's platform (the Add a contact sheet of a core without the contact pages).
  final PhonePlatform? platform;

  /// The computer's "Open Agents" (the home screen switches the section).
  final VoidCallback? onOpenAgents;

  static SettingsHost? maybeOf(BuildContext context) => context.getInheritedWidgetOfExactType<SettingsHost>();

  /// The surface an item draws for; the phone's where no Settings screen says (an item shown on its own).
  static SettingsSurface surfaceOf(BuildContext context) => maybeOf(context)?.surface ?? SettingsSurface.phone;

  @override
  bool updateShouldNotify(SettingsHost oldWidget) =>
      surface != oldWidget.surface || platform != oldWidget.platform || onOpenAgents != oldWidget.onOpenAgents;
}

/// One card of settings: its id (the item's key is `setting-<id>`), the words a search finds it by, and how it is drawn
/// on each surface. [when]: whether it applies now (a core without the feature, a theme without an appearance store).
class SettingsItem {
  const SettingsItem(this.id, {required this.words, this.phone, this.desktop, this.when});

  final String id;
  final List<String> Function(AppLocalizations l) words;
  final WidgetBuilder? phone;
  final WidgetBuilder? desktop;
  final bool Function(BuildContext context)? when;

  WidgetBuilder? builderFor(SettingsSurface s) => s == SettingsSurface.phone ? phone : desktop;

  bool shownOn(BuildContext context, SettingsSurface s) => builderFor(s) != null && (when?.call(context) ?? true);

  Key get key => ValueKey('setting-$id');

  /// The item as [s] draws it, under its key.
  Widget build(BuildContext context, SettingsSurface s) => KeyedSubtree(key: key, child: builderFor(s)!(context));
}

/// A category: a row on the phone that opens its page, an entry on the computer's list. [open]: a category that is an
/// action rather than a page (Invite friends opens Add a contact), on the phone only.
class SettingsCategory {
  const SettingsCategory(this.id,
      {required this.icon, required this.label, required this.group, this.items = const [], this.open});

  final String id;
  final IconData icon;
  final String Function(AppLocalizations l) label;

  /// The phone's top-level card the row is in.
  final int group;
  final List<SettingsItem> items;
  final Future<void> Function(BuildContext context)? open;

  /// The row's key on the phone and the entry's on the computer.
  Key get rowKey => ValueKey('settings-$id');

  List<SettingsItem> shownItems(BuildContext context, SettingsSurface s) =>
      [for (final i in items) if (i.shownOn(context, s)) i];

  bool shownOn(BuildContext context, SettingsSurface s) =>
      open != null ? s == SettingsSurface.phone : shownItems(context, s).isNotEmpty;
}

/// The categories [s] shows now, in the tree's order.
List<SettingsCategory> settingsCategoriesFor(BuildContext context, SettingsSurface s) =>
    [for (final c in settingsTree) if (c.shownOn(context, s)) c];

bool _hasLook(BuildContext context) => AppearanceScope.maybeOf(context) != null;

/// The tree. Groups: 0 me (Profile), 1 the app (Appearance … Network), 2 the computer's own (Agents, Check, Advanced),
/// 3 help and friends.
final List<SettingsCategory> settingsTree = [
  // "Profile", not Signal's "Account": Antenna has no accounts
  SettingsCategory(
    'profile',
    icon: Icons.person_rounded,
    label: (l) => l.settingsSectionProfile,
    group: 0,
    items: [
      // The phone changes my picture from my page at the top (profile_edit.dart)
      SettingsItem('picture',
          words: (l) => [l.profilePicture, l.profilePictureHint], desktop: (_) => const ProfilePictureCard()),
      SettingsItem(
        'username',
        words: (l) => [l.usernameTitle, l.usernameExplain],
        when: (c) => AppScope.of(c).contactsSupported,
        phone: (_) => const InsetGroup(children: [UsernameSettingRow()]),
        desktop: (_) => const UsernameCard(),
      ),
    ],
  ),
  SettingsCategory(
    'appearance',
    icon: Icons.palette_rounded,
    label: (l) => l.settingsAppearance,
    group: 1,
    items: [
      SettingsItem('theme',
          words: (l) => [l.settingsTheme, l.settingsThemeLight, l.settingsThemeDark],
          when: _hasLook,
          phone: (_) => const PhoneThemeSetting(),
          desktop: (_) => const ThemeSetting()),
      SettingsItem('language',
          words: (l) => [l.settingsLanguage, l.langName],
          when: _hasLook,
          phone: (_) => const PhoneLanguageSetting(),
          desktop: (_) => const LanguageSetting()),
      // Text size and font (D-194): the phone's; the computer's text follows its system
      SettingsItem('text-look',
          words: (l) => [l.phoneTextSize, l.phoneFont], when: _hasLook, phone: (_) => const TextLookSettings()),
      // Chat or Code (D-83): agents' terminals run on computers
      SettingsItem('interface',
          words: (l) => [l.settingsInterface, l.settingsInterfaceChat, l.settingsInterfaceCode],
          when: _hasLook,
          desktop: (_) => const InterfaceSetting()),
    ],
  ),
  SettingsCategory(
    'chats',
    icon: Icons.chat_bubble_rounded,
    label: (l) => l.navChats,
    group: 1,
    items: [
      SettingsItem('media-quality',
          words: (l) => [l.phoneMediaOriginalSwitch, l.phoneMediaOriginalSwitchHint],
          when: _hasLook,
          phone: (_) => const MediaQualitySetting()),
      // The folder whose chats come first in All (D-230); hidden for a core without folders
      SettingsItem('folders-main',
          words: (l) => [l.foldersTitle, l.folderShowFirst, l.folderShowFirstHint],
          when: (c) => AppScope.of(c).foldersSupported == true,
          phone: (_) => const FoldersMainSetting(),
          desktop: (_) => const FoldersMainSetting()),
    ],
  ),
  SettingsCategory(
    'notifications',
    icon: Icons.notifications_rounded,
    label: (l) => l.settingsCatNotifications,
    group: 1,
    items: [
      SettingsItem('notify-preview',
          words: (l) => [l.phoneNotifyPreview, l.phoneNotifyContent, l.phoneNotifyName, l.phoneNotifyNothing],
          when: (c) => AppScope.of(c).notifyPreview != null,
          phone: (_) => const NotifyPreviewSetting()),
    ],
  ),
  SettingsCategory(
    'privacy',
    icon: Icons.lock_rounded,
    label: (l) => l.settingsCatPrivacy,
    group: 1,
    items: [
      // One switch for chats and groups, kept by the core; hidden for a core without it
      SettingsItem('read-receipts',
          words: (l) => [l.settingsReadReceipts, l.settingsReadReceiptsHint],
          when: (c) => AppScope.of(c).readReceipts != null,
          phone: (_) => const ReadReceiptsSetting(),
          desktop: (_) => const ReadReceiptsSetting()),
      // How Antenna opens and locks: Face ID or Touch ID (D-102), the PIN and password (D-170), Lock now
      SettingsItem('security',
          words: (l) => [l.touchIdSetting, l.pinSettingsChange, l.phoneLock, l.settingsKeys, l.commonLockKeys],
          phone: (_) => const PhoneSecurityGroup(),
          desktop: (_) => const DesktopSecuritySettings()),
    ],
  ),
  SettingsCategory(
    'network',
    icon: Icons.wifi_rounded,
    label: (l) => l.settingsSectionNetwork,
    group: 1,
    items: [
      // Delivery while offline (D-162): on by itself on a phone, off by default on a computer
      SettingsItem('mailbox',
          words: (l) => [l.mailboxTitle, l.phoneMailboxHint],
          when: (c) => AppScope.of(c).mailboxSupported,
          phone: (_) => const PhoneMailboxSetting(),
          desktop: (_) => const MailboxCard()),
      // Android's background connection (D-142)
      SettingsItem('stay-connected',
          words: (l) => [l.androidStayConnected, l.androidStayConnectedHint],
          when: (_) => AndroidPhone.instance != null,
          phone: (_) => const StayConnectedSetting()),
      // The local network without internet (D-77): a computer's daemon
      SettingsItem('lan',
          words: (l) => [l.lanTitle, l.lanAbout],
          when: (c) => AppScope.of(c).lanSupported,
          desktop: (_) => const LanCard()),
    ],
  ),
  SettingsCategory(
    'agents',
    icon: Icons.smart_toy_rounded,
    label: (l) => l.settingsSectionAgents,
    group: 2,
    items: [
      SettingsItem('role-preset', words: (l) => [l.settingsSectionAgents], desktop: (_) => const RolePresetCard()),
      SettingsItem('agents',
          words: (l) => [l.navAgents, l.settingsAgentsHint, l.settingsAgentsOpen],
          desktop: (_) => const AgentsSetting()),
    ],
  ),
  SettingsCategory(
    'check',
    icon: Icons.fact_check_rounded,
    label: (l) => l.settingsSectionCheck,
    group: 2,
    items: [
      SettingsItem('check',
          words: (l) => [l.settingsSectionCheck], desktop: (_) => const SectionCard(child: CheckPanel())),
    ],
  ),
  SettingsCategory(
    'advanced',
    icon: Icons.settings_rounded,
    label: (l) => l.settingsSectionAdvanced,
    group: 2,
    items: [
      SettingsItem('daemon',
          words: (l) => ['Daemon', l.commonCliCommand, l.commonStopDaemon], desktop: (_) => const DaemonSetting()),
      SettingsItem('updates', words: (l) => [l.updateTitle, l.updateAbout], desktop: (_) => const UpdatesCard()),
    ],
  ),
  // Experimental features (AGENTS principle 1): each off by default, each with its own switch here
  SettingsCategory(
    'experimental',
    icon: Icons.science_rounded,
    label: (l) => l.settingsCatExperimental,
    group: 2,
    items: [
      // The words of a voice message while it is recorded (D-223): where the phone records voice messages
      SettingsItem('voice-text',
          words: (l) => [l.voiceTextSetting, l.voiceTextSettingHint, l.settingsCatExperimental],
          when: (_) => VoiceFolder.instance != null && VoiceNotes.instance != null,
          phone: (_) => const VoiceTextSetting()),
    ],
  ),
  SettingsCategory(
    'help',
    icon: Icons.help_rounded,
    label: (l) => l.settingsSectionHelp,
    group: 3,
    items: [
      // The first-run tour, any time (D-151)
      SettingsItem('tour',
          words: (l) => [l.settingsTourShow, l.settingsTourTitle],
          phone: (_) => const PhoneTourSetting(),
          desktop: (_) => const TourSetting()),
      // Content-free error reports to Antenna Support (D-183)
      SettingsItem('error-reports',
          words: (l) => [l.supportErrorReports, l.supportErrorReportsHint],
          when: _hasLook,
          phone: (_) => const ErrorReportsSetting(),
          desktop: (_) => const ErrorReportsSetting()),
      // The app's version (the computer's is on Advanced → Updates)
      SettingsItem('about', words: (l) => [l.phoneAbout], phone: (_) => const PhoneAboutSetting()),
    ],
  ),
  SettingsCategory(
    'invite',
    icon: Icons.person_add_alt_1_rounded,
    label: (l) => l.settingsCatInvite,
    group: 3,
    open: (context) async {
      final platform = SettingsHost.maybeOf(context)?.platform;
      await openAddContact(context, page: true, legacy: () async {
        if (platform != null) await showAddContactSheet(context, platform);
      });
    },
  ),
];

/// Settings → Help → "Show the tour again" on the phone. The tour runs over the chat list: the home screen closes the
/// pages above it when the tour starts.
class PhoneTourSetting extends StatelessWidget {
  const PhoneTourSetting({super.key});

  @override
  Widget build(BuildContext context) => InsetGroup(children: [
        InsetRow(
          key: const Key('tour-show'),
          icon: Icons.tour_rounded,
          label: context.l.settingsTourShow,
          onTap: () => TourScope.read(context)?.tour.start(),
        ),
      ]);
}

/// Settings → Network → "Stay connected in the background" (Android, D-142).
class StayConnectedSetting extends StatelessWidget {
  const StayConnectedSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final a = AndroidPhone.instance;
    if (a == null) return const SizedBox.shrink();
    final l = context.l;
    return ListenableBuilder(
      listenable: a,
      builder: (context, _) => InsetGroup(
        footer: Text(l.androidStayConnectedHint),
        children: [
          InsetRow(
            icon: Icons.sync_rounded,
            label: l.androidStayConnected,
            trailing: Switch.adaptive(
              key: const Key('phone-stay-connected'),
              value: a.stayConnected,
              onChanged: (on) => unawaited(a.setStayConnected(on)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Settings › Experimental › "Voice message text" (D-223): off by default. On, a voice message's words are recognised
/// on the phone while it is recorded, shown above the bar and sent with it; off, the recorder is the one of before.
class VoiceTextSetting extends StatefulWidget {
  const VoiceTextSetting({super.key});

  @override
  State<VoiceTextSetting> createState() => _VoiceTextSettingState();
}

class _VoiceTextSettingState extends State<VoiceTextSetting> {
  @override
  Widget build(BuildContext context) {
    final folder = VoiceFolder.instance;
    final l = context.l;
    return InsetGroup(
      footer: Text(l.voiceTextSettingHint),
      children: [
        InsetRow(
          icon: Icons.subtitles_outlined,
          label: l.voiceTextSetting,
          subtitle: const Align(alignment: AlignmentDirectional.centerStart, child: ExperimentalTag()),
          trailing: Switch.adaptive(
            key: const Key('voice-text-switch'),
            value: folder?.voiceText ?? false,
            onChanged: folder == null ? null : (on) => setState(() => folder.voiceText = on),
          ),
        ),
      ],
    );
  }
}
