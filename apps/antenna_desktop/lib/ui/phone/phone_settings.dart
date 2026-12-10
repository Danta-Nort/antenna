// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's Settings (D-152) as Signal's iOS Settings (the owner, 2026-12-01 and T-34): my page on top
// (settings_header.dart: the photo, the name, the @name, the QR button), then the categories of the settings tree
// (settings_tree.dart) as rows in grouped cards: Profile; Appearance, Chats, Notifications, Privacy, Network; Help and
// Invite friends. Each row opens its category's page with its cards; the top level holds no switches. The computer
// draws the same tree (settings_page.dart). The window's own settings (agents on this computer, the terminal command,
// updates, local models) are not on a phone: the store updates the app, and agents run on computers.
//
// Pulling the page down stretches the photo into the big picture first. With a picture to show, the big picture then
// stays, as Telegram's profile photo does, until the page is scrolled up again; a second pull past it reads everything
// again from the core, as pull to refresh did here (a small spinner in the header says so). With no picture (my initial
// on the brand blue), the stretch springs back and the same longer pull reads everything again.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/phone_platform.dart';
import '../../host/push_host.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../version.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../contacts/my_qr.dart' show showMyQrSheet;
import '../home/tour.dart';
import '../settings/settings_items.dart' show SettingSwitch;
import '../settings/settings_tree.dart';
import '../widgets/dev_text.dart';
import '../widgets/inset_group.dart';
import 'profile_edit.dart';
import 'settings_header.dart';

/// Scrolls on every platform with the bounce the photo stretches on, also when the page is shorter than the screen.
const settingsPhysics = AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics());

class PhoneSettings extends StatefulWidget {
  const PhoneSettings({super.key, required this.platform});

  final PhonePlatform platform;

  @override
  State<PhoneSettings> createState() => _PhoneSettingsState();
}

class _PhoneSettingsState extends State<PhoneSettings> with SingleTickerProviderStateMixin {
  bool _refreshing = false;

  /// The big picture that stays: 0 (my round photo) … 1 (the photo as tall as the screen is wide).
  late final AnimationController _big = AnimationController(vsync: this, duration: const Duration(milliseconds: 280));

  /// The big picture came in during the drag under way: that drag does not also read everything again.
  bool _keptThisDrag = false;

  /// There is a picture that can stay big; set on every build.
  bool _canKeep = false;

  @override
  void dispose() {
    _big.dispose();
    super.dispose();
  }

  bool get _kept => _big.value > 0 && _big.status != AnimationStatus.reverse;

  void _animate(double to) {
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    unawaited(_big.animateTo(to, duration: still ? Duration.zero : null, curve: Curves.easeOutCubic));
  }

  /// Pulled far enough: the picture stays big when it can and does not yet; otherwise the @name, offline delivery
  /// and the rest are read again from the core. The header calls this from its layout, so the work starts after the
  /// frame.
  Future<void> _pulled() async {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_canKeep && !_kept) {
        _keptThisDrag = true;
        unawaited(HapticFeedback.lightImpact());
        _animate(1);
      } else if (!_keptThisDrag) {
        unawaited(_refresh());
      }
    });
  }

  /// Scrolled up into the page, the big picture goes back into its circle; a drag's end lets the next pull read again.
  bool _scrolled(ScrollNotification n) {
    if (n is ScrollEndNotification) _keptThisDrag = false;
    if (n is ScrollUpdateNotification && n.metrics.pixels > 8 && _kept) _animate(0);
    // The header folds into its own bar with its own hairline: the app bar above does not also tint itself as if
    // content ran under it (it reads only the updates; a drag's start still reaches the keyboard's release above)
    return n is ScrollUpdateNotification;
  }

  Future<void> _refresh() async {
    if (_refreshing || !mounted) return;
    unawaited(HapticFeedback.lightImpact());
    setState(() => _refreshing = true);
    await AppScope.read(context).refreshAll();
    if (mounted) setState(() => _refreshing = false);
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final note = MeHeaderText.of(context).note != null;
    final ext = meHeaderExtents(context, note: note);
    _canKeep = m.pictureOfMine() != null;
    if (!_canKeep && _big.value > 0) {
      // The picture was removed while big: back to the circle, without a motion for something no longer there
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_canKeep) _big.value = 0;
      });
    }
    final big = _canKeep ? meHeaderBig(context, ext.open) : null;
    return SettingsHost(
      surface: SettingsSurface.phone,
      platform: widget.platform,
      child: ColoredBox(
      color: insetPageColor,
      child: NotificationListener<ScrollNotification>(
        onNotification: _scrolled,
        // Only the header follows the big picture's motion: the rows are the same widget on every frame of it
        child: AnimatedBuilder(
          animation: _big,
          child: _rows(context),
          builder: (context, rows) => CustomScrollView(
            key: const Key('phone-settings-pull'),
            physics: settingsPhysics,
            slivers: [
              SliverPersistentHeader(
                pinned: true,
                delegate: MeHeaderDelegate(
                  open: ext.open,
                  folded: ext.folded,
                  big: big,
                  expand: _big.value,
                  refreshing: _refreshing,
                  onEdit: () => unawaited(openProfileEdit(context)),
                  onQr: m.contactsSupported ? () => unawaited(showMyQrSheet(context)) : null,
                  onPulled: _pulled,
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.only(top: 8, bottom: 24),
                // One column, all of it built: a short page, and every row findable while it is off screen
                sliver: SliverToBoxAdapter(child: rows),
              ),
              // The categories are a short page: room under them so a scroll can always fold my page into its bar,
              // as iOS's large titles fold on a short list
              SliverLayoutBuilder(
                builder: (context, c) => SliverToBoxAdapter(
                  child: SizedBox(
                      height: math.max(0, c.viewportMainAxisExtent - c.precedingScrollExtent + ext.open - ext.folded)),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
    );
  }

  /// The categories under my page: one card of rows per group of the tree, each row opening its category.
  Widget _rows(BuildContext context) {
    final l = context.l;
    final groups = <int, List<SettingsCategory>>{};
    // The rows depend on what the core has (a category with nothing in it is not shown): built under the host
    final cats = settingsCategoriesFor(context, SettingsSurface.phone);
    for (final c in cats) {
      (groups[c.group] ??= []).add(c);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final g in groups.values)
        InsetGroup(children: [
          for (final c in g)
            InsetRow(
              key: c.rowKey,
              icon: c.icon,
              label: c.label(l),
              onTap: () => unawaited(c.open?.call(context) ?? pushSettingsCategory(context, c)),
            ),
        ]),
    ]);
  }
}

/// Opens [category]'s page over the tabs, as every phone page opens: it slides in and goes back with Back or the
/// swipe from the left edge (phone_scale.dart). The page keeps what Settings gives its items (the host, the tour).
Future<void> pushSettingsCategory(BuildContext context, SettingsCategory category) {
  final host = SettingsHost.maybeOf(context);
  final tour = TourScope.read(context);
  return Navigator.of(context).push<void>(MaterialPageRoute(
    settings: RouteSettings(name: 'settings/${category.id}'),
    builder: (_) {
      Widget page = SettingsCategoryPage(category);
      if (tour != null) page = TourScope(tour: tour.tour, anchors: tour.anchors, child: page);
      return SettingsHost(
          surface: SettingsSurface.phone, platform: host?.platform, onOpenAgents: host?.onOpenAgents, child: page);
    },
  ));
}

/// One category's page: its title in the bar with Back at the left, its cards on the grouped background.
class SettingsCategoryPage extends StatelessWidget {
  const SettingsCategoryPage(this.category, {super.key});

  final SettingsCategory category;

  @override
  Widget build(BuildContext context) => Scaffold(
        key: ValueKey('settings-page-${category.id}'),
        backgroundColor: insetPageColor,
        appBar: AppBar(backgroundColor: insetPageColor, title: Text(category.label(context.l))),
        body: SafeArea(
          top: false,
          child: ListView(
            physics: settingsPhysics,
            padding: const EdgeInsets.only(top: 8, bottom: 24),
            children: [
              for (final item in category.shownItems(context, SettingsSurface.phone))
                item.build(context, SettingsSurface.phone),
            ],
          ),
        ),
      );
}

/// Settings → Help → About: the app's version. The core's build and relay are developer text: a release build shows
/// the app's version only.
class PhoneAboutSetting extends StatelessWidget {
  const PhoneAboutSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final st = AppScope.of(context).status;
    final dev = st != null && showDeveloperText(context);
    return InsetGroup(children: [
      InsetRow(
        key: const Key('phone-about'),
        icon: Icons.info_outline_rounded,
        label: context.l.phoneAbout,
        subtitle: Text([appVersionLine, if (dev) st.daemon, if (dev) 'Relay ${st.relay}'].join('\n')),
      ),
    ]);
  }
}

/// Settings → Privacy → "Read receipts": one switch for chats and groups, mutual as Signal's and WhatsApp's (off: none
/// sent, none shown), on both surfaces. The core keeps it and does both; a failed change is said and the switch goes
/// back.
class ReadReceiptsSetting extends StatelessWidget {
  const ReadReceiptsSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    return SettingSwitch(
      cardKey: const Key('phone-privacy'),
      id: 'read-receipts',
      icon: Icons.done_all_rounded,
      label: l.settingsReadReceipts,
      hint: l.settingsReadReceiptsHint,
      switchKey: const Key('read-receipts'),
      value: m.readReceipts ?? true,
      onChanged: (on) => unawaited(_set(context, on)),
    );
  }

  Future<void> _set(BuildContext context, bool on) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final l = context.l;
    final err = await AppScope.read(context).setReadReceipts(on);
    if (err == null) return;
    final why = err is XControlException ? err.message : l.commonFailed;
    messenger?.showSnackBar(SnackBar(key: const Key('read-receipts-failed'), content: Text(l.groupActionFailed(why))));
  }
}

/// Settings → Help → "Send error reports" (D-183), on both surfaces: on unless the person turns it off, with one line
/// of what goes.
class ErrorReportsSetting extends StatelessWidget {
  const ErrorReportsSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    // Content-free error reports to Antenna Support (D-183), on by default; the hint says what goes and what never does
    return SettingSwitch(
      id: 'error-reports',
      icon: Icons.support_agent_rounded,
      label: l.supportErrorReports,
      hint: l.supportErrorReportsHint,
      switchKey: const Key('error-reports'),
      value: look?.sendErrorReports ?? true,
      onChanged: look == null
          ? null
          : (on) {
              look.sendErrorReports = on;
              AppScope.read(context).errorReportsOn = on;
            },
    );
  }
}

/// Settings → Chats → "Send photos and videos: Original / Smaller" (D-159): Original, the camera's own file, unless the
/// owner chose Smaller. The composer's "Original" switch changes it for one send.
class MediaQualitySetting extends StatelessWidget {
  const MediaQualitySetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final look = AppearanceScope.maybeOf(context);
    final original = look?.sendMediaOriginal ?? true;
    // One switch, on by default: photos and videos go as the camera made them; off sends lighter copies (D-159;
    // owner, 2026-12-01: no per-send toggle on the phone)
    return InsetGroup(
      footer: Text(l.phoneMediaOriginalSwitchHint),
      children: [
        InsetRow(
          icon: Icons.photo_library_rounded,
          label: l.phoneMediaOriginalSwitch,
          trailing: Switch.adaptive(
            key: const Key('phone-media-original-switch'),
            value: original,
            onChanged: look == null
                ? null
                : (v) {
                    look.sendMediaOriginal = v;
                    AppScope.read(context).mediaOriginalDefault = v;
                  },
          ),
        ),
      ],
    );
  }
}

/// Settings → Notifications → "Notifications show: Name and message / Name only / Nothing" (D-164), as Signal's
/// "Show". Only for contacts at trust level 2 and above (D-184): for the others a notification says "New message"
/// whatever is chosen.
class NotifyPreviewSetting extends StatelessWidget {
  const NotifyPreviewSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final current = m.notifyPreview ?? NotifyPreview.content;
    Widget fit(String text, String key) =>
        FittedBox(fit: BoxFit.scaleDown, child: Text(text, key: Key(key), maxLines: 1));
    return InsetGroup(
      footer: Text(l.phoneNotifyPreviewHint),
      children: [
        InsetChoice(
          icon: Icons.notifications_rounded,
          label: l.phoneNotifyPreview,
          choice: SegmentedButton<NotifyPreview>(
            key: const Key('phone-notify-preview'),
            showSelectedIcon: false,
            style: insetSegmentStyle(),
            segments: [
              ButtonSegment(value: NotifyPreview.content, label: fit(l.phoneNotifyContent, 'phone-notify-content')),
              ButtonSegment(value: NotifyPreview.name, label: fit(l.phoneNotifyName, 'phone-notify-name')),
              ButtonSegment(value: NotifyPreview.nothing, label: fit(l.phoneNotifyNothing, 'phone-notify-nothing')),
            ],
            selected: {current},
            onSelectionChanged: (s) => unawaited(AppScope.read(context).setNotifyPreview(s.first)),
          ),
        ),
      ],
    );
  }
}
