// SPDX-License-Identifier: AGPL-3.0-only
// The contact card on the phone, for a person (maintainer decision after the contacts walk-through): the picture, the
// name (rename), the @name when the daemon knows it, the media, how close the person is (CONTROL §42, first: it is
// what a person decides about a person), the security code, and Delete contact. The trust level, one line per people
// level, and everything the computer's card says besides (network, presence, the level's rights, the encryption and
// history facts, agents, wake, the link's details) wait under one quiet "Agents and files", unchanged: they decide what
// the contact's agents may do with files and tools. The computer keeps its card (contact_panel.dart).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/contact_names.dart';
import '../../state/messages.dart' show describeError;
import '../../state/support_contact.dart';
import '../../state/threads.dart';
import '../../state/trust.dart';
import '../../theme/x_theme.dart';
import '../agents/wake_ui.dart';
import '../app_scope.dart';
import '../chat/chat_media.dart' show pictureGallery;
import '../chat/wake_sheet.dart' show showWakeSheet;
import '../contacts/verify_page.dart' show openVerify;
import '../files/media_files.dart';
import '../groups/group_media.dart' show MediaSquare;
import '../groups/group_rows.dart' show GroupAvatar, openGroupChat;
import '../groups/group_text.dart' show groupInviteError;
import '../phone/phone_tab_bar.dart' show GlassCapsule;
import '../search/search_page.dart';
import '../security/owner_confirm.dart';
import '../widgets/badges.dart';
import '../widgets/contact_name.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/person_avatar.dart';
import '../widgets/pull_refresh.dart';
import '../widgets/sheet_close.dart';
import '../widgets/username_line.dart';
import 'closeness_picker.dart';
import 'contact_panel.dart';
import 'file_prefs_section.dart';
import 'phone_media_page.dart' show mediaOf;
import 'profile_parts.dart';

/// The people levels a phone offers (level 5, the owner's own computer, is chosen when pairing, not here).
const _peopleLevels = [1, 2, 3, 4];

class PhoneContactCard extends StatelessWidget {
  const PhoneContactCard({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final c = m.selected;
    if (c == null) return const SizedBox.shrink();
    final l = context.l;
    // Photos and videos, as Signal's All media
    final images = mediaOf(m.filesOfLink(c.linkId));
    final gallery = pictureGallery(m, images);
    final common = [
      for (final g in m.listedGroups)
        if (g.isMember && g.members.any((x) => x.linkId == c.linkId)) g,
    ];
    final canAdd = m.listedGroups.any((g) => g.isMember && g.sequencer && !g.members.any((x) => x.linkId == c.linkId));
    final muted = m.chatNotify(c.linkId, ThreadKey.person) == ChatNotify.off;
    final calls = m.callsAvailable && c.peerKind != 'agent';
    final blocked = c.closeness == Closeness.blocked;
    return ColoredBox(
      color: XColors.bg0,
      // Built whole (a short page): every card is there at once, for the eye and for tests. Pull to refresh reads the
      // contact again from the core (and everything else the app shows)
      child: PullToRefresh(
        key: const Key('phone-card-pull'),
        child: SingleChildScrollView(
        key: const Key('phone-card'),
        physics: pullPhysics,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _Head(c),
        const SizedBox(height: 16),
        // Large round buttons in Signal's order (Video, Voice, Mute, Search): only what works today
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          if (calls) ...[
            ProfileRoundButton('card-video', Icons.videocam_outlined, l.cardVideo,
                () => m.startCall(c.linkId, video: true)),
            ProfileRoundButton(
                'card-voice', Icons.call_outlined, l.cardVoice, () => m.startCall(c.linkId, video: false)),
          ],
          ProfileRoundButton(
              muted ? 'card-unmute' : 'card-mute',
              muted ? Icons.notifications_off_outlined : Icons.notifications_none_rounded,
              muted ? l.chatActionUnmute : l.chatActionMute,
              () => unawaited(m.setChatNotify(
                  c.linkId, ThreadKey.person, muted ? ChatNotify.byDefault : ChatNotify.off))),
          ProfileRoundButton('card-search', Icons.search_rounded, l.cardSearch,
              () => unawaited(openSearch(context, linkId: c.linkId, closeBehind: 1))),
        ]),
        const SizedBox(height: 24),
        _Card(key: const Key('card-settings'), children: [
          ProfileRow('card-nickname', Icons.badge_outlined, l.cardNickname, () => showContactRename(context, c)),
          ProfileRow('card-notifications', Icons.notifications_none_rounded, l.chatMenuNotifications,
              () => unawaited(_notifications(context, c)),
              value: muted ? l.chatNotifyOff : null),
          ProfileRow('card-verify', Icons.verified_user_outlined, l.verifyTitle, () => openVerify(context, c.linkId),
              value: c.isVerified ? l.verifyScannedInPerson : null),
        ]),
        const SizedBox(height: 16),
        _Card(key: const Key('card-all-media'), children: [
          ProfileRow('card-media', Icons.perm_media_outlined, l.cardAllMedia,
              () => showMediaAndFiles(context, c, k: ThreadKey.person, closeBehind: 1),
              value: images.isEmpty ? null : l.cardSeeAll),
          if (images.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: LayoutBuilder(builder: (context, box) {
                const gap = 4.0;
                final side = (box.maxWidth - gap * 3) / 4;
                return Row(key: const Key('card-media-thumbs'), children: [
                  for (final (i, f) in images.take(4).indexed) ...[
                    if (i > 0) const SizedBox(width: gap),
                    MediaSquare(f, side: side, gallery: gallery, m: m),
                  ],
                ]);
              }),
            ),
        ]),
        if (common.isNotEmpty || canAdd) ...[
          const SizedBox(height: 16),
          _SectionTitle(l.cardGroupsInCommon(common.length)),
          _Card(key: const Key('card-groups'), children: [
            if (canAdd)
              ProfileRow('card-add-to-group', Icons.group_add_outlined, l.cardAddToGroup,
                  () => unawaited(_addToGroup(context, c)),
                  accent: true),
            for (final g in common)
              ListTile(
                key: Key('card-group-${g.groupId.substring(0, 8)}'),
                leading: GroupAvatar(g.name, size: 36, picture: m.groupPicture(g.photo)),
                title: Text(g.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.body),
                subtitle: Text(l.groupMembersCount(g.members.length), style: XText.bodyDim),
                onTap: () {
                  Navigator.of(context).pop();
                  openGroupChat(context, g.groupId);
                },
              ),
          ]),
        ],
        if (m.closenessShown(c)) ...[
          const SizedBox(height: 16),
          _Card(children: [
            Padding(padding: const EdgeInsets.all(12), child: ClosenessSection(c, key: ValueKey('closeness-${c.linkId}'))),
          ]),
        ],
        const SizedBox(height: 16),
        _Card(children: [
          if (m.canRing(c))
            ProfileRow('card-wake', Icons.alarm_rounded, l.wakeAction, () => unawaited(showWakeSheet(context, c))),
          // The trust level and the rest of the computer's card: what the contact's agents may do (unchanged)
          ProfileRow('card-more', Icons.tune_rounded, l.cardAgentsFiles, () => unawaited(_more(context))),
        ]),
        const SizedBox(height: 16),
        _Card(key: const Key('card-danger'), children: [
          ProfileRow(blocked ? 'card-unblock' : 'card-block', Icons.block_rounded,
              blocked ? l.cardUnblockUser : l.cardBlockUser,
              () => unawaited(_block(context, c, blocked: blocked)),
              danger: true),
          // Antenna Support is muted or archived like any chat, never deleted by accident (D-180)
          if (!isSupportContact(c))
          ProfileRow('card-delete', Icons.person_remove_outlined, l.cardDeleteContact, () => unawaited(() async {
                if (!await confirmRevokeContact(context, c) || !context.mounted) return;
                Navigator.of(context).popUntil((route) => route.isFirst);
              }()),
              danger: true),
        ]),
      ]))),
    );
  }

  /// Sounds and notifications: every message, or none.
  static Future<void> _notifications(BuildContext context, ContactInfo c) async {
    final m = AppScope.read(context);
    final l = context.l;
    final now = m.chatNotify(c.linkId, ThreadKey.person);
    final pick = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: XColors.bg1,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final (v, label) in [(ChatNotify.byDefault, l.chatNotifyAll), (ChatNotify.off, l.chatNotifyOff)])
            ListTile(
              key: Key('card-notify-$v'),
              title: Text(label, style: XText.title),
              trailing: (v == ChatNotify.off) == (now == ChatNotify.off)
                  ? Icon(Icons.check_rounded, color: XColors.accent)
                  : null,
              onTap: () => Navigator.pop(sheet, v),
            ),
          const SheetCancelTile(),
        ]),
      ),
    );
    if (pick != null) await m.setChatNotify(c.linkId, ThreadKey.person, pick);
  }

  /// One of my groups (I am its admin) that the contact is not in yet: it is invited.
  static Future<void> _addToGroup(BuildContext context, ContactInfo c) async {
    final m = AppScope.read(context);
    final groups = [
      for (final g in m.listedGroups)
        if (g.isMember && g.sequencer && !g.members.any((x) => x.linkId == c.linkId)) g,
    ];
    final pick = await showModalBottomSheet<GroupInfo>(
      context: context,
      backgroundColor: XColors.bg1,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final g in groups)
            ListTile(
              key: Key('card-add-group-${g.groupId.substring(0, 8)}'),
              leading: GroupAvatar(g.name, size: 36, picture: m.groupPicture(g.photo)),
              title: Text(g.name, style: XText.title),
              onTap: () => Navigator.pop(sheet, g),
            ),
          const SheetCancelTile(),
        ]),
      ),
    );
    if (pick == null) return;
    final failed = await m.inviteToGroup(pick.groupId, [c.linkId]);
    if (failed.isNotEmpty && context.mounted) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(groupInviteError(context.l, failed.values.first))));
    }
  }

  /// Block (Closeness: Blocked) after an action sheet; Unblock goes back to Normal.
  static Future<void> _block(BuildContext context, ContactInfo c, {required bool blocked}) async {
    final m = AppScope.read(context);
    final l = context.l;
    if (!blocked) {
      final ok = await showModalBottomSheet<bool>(
        context: context,
        backgroundColor: XColors.bg1,
        builder: (sheet) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
              child: Text(l.closenessBlockedLine, style: XText.bodyDim, textAlign: TextAlign.center),
            ),
            ListTile(
              key: const Key('card-block-confirm'),
              title: Text(l.cardBlockUser,
                  textAlign: TextAlign.center, style: XText.title.copyWith(color: XColors.danger)),
              onTap: () => Navigator.pop(sheet, true),
            ),
            const SheetCancelTile(),
          ]),
        ),
      );
      if (ok != true) return;
    }
    final err = await m.setCloseness(c.linkId, blocked ? Closeness.normal : Closeness.blocked);
    if (err != null && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(describeError(l, err))));
    }
  }

  /// The trust level and everything else the computer's card says, on a page of its own.
  static Future<void> _more(BuildContext context) => Navigator.of(context).push<void>(MaterialPageRoute(
        builder: (ctx) {
          final m = AppScope.of(ctx);
          final c = m.selected;
          return Scaffold(
            key: const Key('card-more-page'),
            backgroundColor: XColors.bg1,
            appBar: AppBar(backgroundColor: XColors.bg1, title: Text(ctx.l.cardAgentsFiles)),
            body: c == null
                ? const SizedBox.shrink()
                : ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 32), children: [
                    _Levels(c, key: ValueKey('phone-levels-${c.linkId}')),
                    const SizedBox(height: 24),
                    TrustSection(c, editable: false, rightsOnly: true, key: ValueKey('trust-${c.linkId}')),
                    const SizedBox(height: 24),
                    NetSection(c),
                    const SizedBox(height: 24),
                    CryptoSection(c),
                    const SizedBox(height: 24),
                    HistorySection(c),
                    const SizedBox(height: 24),
                    AuditSection(c, key: ValueKey('log-${c.linkId}-${c.trust}')),
                    if (c.trust >= 5) ...[const SizedBox(height: 24), FilePrefsSection(c)],
                    const SizedBox(height: 24),
                    ContactAgentsSection(c),
                    const SizedBox(height: 24),
                    WakeContactSection(c),
                    const SizedBox(height: 24),
                    LinkSection(c),
                  ]),
          );
        },
      ));
}

/// The phone's contact page as a full-height sheet from the chat's bar, as Signal's: ✕ top left, then the page.
/// Edit top right changes my own name for them (the nickname), as Signal's Edit opens the contact's name.
Future<void> showPhoneContactSheet(BuildContext context) => showPhoneProfileSheet(context,
    key: const Key('contact-card-page'),
    child: const PhoneContactCard(),
    onEdit: (sheet) {
      if (AppScope.read(sheet).selected case final c?) unawaited(showContactRename(sheet, c));
    });

/// The full-height profile sheet the contact page uses: ✕ top left, Edit top right when [onEdit] is given, then
/// [child]. An agent's profile in the Agents tab opens in the same sheet (D-205), so a person and an agent look the
/// same.
Future<void> showPhoneProfileSheet(BuildContext context,
        {required Widget child, Key? key, void Function(BuildContext sheet)? onEdit}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: XColors.bg0,
      builder: (sheet) => SizedBox(
        key: key,
        height: MediaQuery.sizeOf(sheet).height,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            child: Row(children: [
              GlassCapsule(
                child: IconButton(
                  key: const Key('card-close'),
                  tooltip: sheet.l.commonClose,
                  onPressed: () => Navigator.of(sheet).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ),
              const Spacer(),
              if (onEdit != null)
                GlassCapsule(
                  child: TextButton(
                    key: const Key('card-edit'),
                    onPressed: () => onEdit(sheet),
                    child: Text(sheet.l.commonEdit, style: const TextStyle(fontWeight: FontWeight.w600)),
                  ),
                ),
            ]),
          ),
          Expanded(child: child),
        ]),
      ),
    );

/// An inset-grouped card, as iOS Settings has.
class _Card extends StatelessWidget {
  const _Card({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Material(
        color: XColors.bg1,
        borderRadius: BorderRadius.circular(XRadius.l),
        clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final (i, w) in children.indexed) ...[
            if (i > 0) Divider(height: 1, indent: 52, color: XColors.line),
            w,
          ],
        ]),
      );
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text(text, key: const Key('card-groups-title'), style: XText.title.copyWith(fontWeight: FontWeight.w600)),
      );
}

/// The picture, the name (a tap shows the details: the name and the @name), as Signal's.
class _Head extends StatelessWidget {
  const _Head(this.c);
  final ContactInfo c;

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      PersonAvatar(c, size: 96),
      const SizedBox(height: 12),
      InkWell(
        key: const Key('card-name-details'),
        borderRadius: BorderRadius.circular(XRadius.m),
        onTap: () => unawaited(_details(context, c)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(
              child: Text(contactName(context.l, c),
                  key: const Key('card-name'),
                  overflow: TextOverflow.ellipsis,
                  style: XText.h2.copyWith(fontWeight: FontWeight.w700),
                  textAlign: TextAlign.center),
            ),
            Icon(Icons.chevron_right_rounded, color: XColors.textMute),
          ]),
        ),
      ),
      // Their @name: a tap copies it, a long press shares it; "@name not set" while none is known
      UsernameLine(c.username ?? c.peerUsername, key: const Key('card-username-line')),
      if (shownContactName(c) == null) NamePrompt(c),
    ]);
  }

  /// The name and the @name, with the nickname (my own name for them) changeable.
  static Future<void> _details(BuildContext context, ContactInfo c) => Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (ctx) {
          final m = AppScope.of(ctx);
          final now = m.contactById(c.linkId) ?? c;
          return Scaffold(
            key: const Key('card-details-page'),
            backgroundColor: XColors.bg0,
            appBar: AppBar(backgroundColor: XColors.bg0),
            body: ListView(padding: const EdgeInsets.all(16), children: [
              _Card(children: [
                ProfileRow('card-details-nickname', Icons.badge_outlined, contactName(ctx.l, now),
                    () => showContactRename(ctx, now),
                    value: ctx.l.cardNickname),
                if (now.username ?? now.peerUsername case final u?)
                  ListTile(
                    key: const Key('card-username'),
                    leading: Icon(Icons.alternate_email_rounded, color: XColors.textDim),
                    title: Text('@$u', style: XText.body),
                  ),
              ]),
            ]),
          );
        }),
      );
}

/// The level, one line per people level; a tap asks for the PIN or Face ID and changes it.
class _Levels extends StatefulWidget {
  const _Levels(this.c, {super.key});
  final ContactInfo c;

  @override
  State<_Levels> createState() => _LevelsState();
}

class _LevelsState extends State<_Levels> {
  /// The level being set while the daemon works (not while the PIN prompt is open).
  int? _busy;

  /// A change is under way, its prompt maybe open: a second tap does not start another.
  bool _asking = false;
  Object? _error;

  Future<void> _set(int level) async {
    final c = widget.c;
    if (level == c.trust || _asking) return;
    final l = context.l;
    final m = AppScope.read(context);
    _asking = true;
    setState(() => _error = null);
    final (_, err) = await confirmOwner(
      context,
      action: l.trustChangeAction(contactName(l, c), trustGlyph(c.trust), trustGlyph(level)),
      cli: 'antenna trust ${c.label} $level',
      run: (auth) {
        if (mounted) setState(() => _busy = level);
        return m.setTrust(c.linkId, level, auth);
      },
    );
    _asking = false;
    if (!mounted) return;
    setState(() {
      _busy = null;
      _error = err;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final c = widget.c;
    String line(int level) => switch (level) {
          1 => l.phoneTrust1,
          2 => l.phoneTrust2,
          3 => l.phoneTrust3,
          _ => l.phoneTrust4,
        };
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionLabel(l.cardTrust),
      // The owner's own computer is not a people level: said as it is, and left to the computer's card to change.
      if (c.trust == 5)
        LevelRow(
          key: const Key('phone-level-5'),
          name: l.trustSelfName,
          line: l.trustSelfMeaning,
          selected: true,
          busy: false,
          onTap: null,
        ),
      for (final level in _peopleLevels)
        LevelRow(
          key: Key('phone-level-$level'),
          name: TrustLevel.of(level).name(l),
          line: line(level),
          selected: c.trust == level,
          busy: _busy == level,
          onTap: () => unawaited(_set(level)),
        ),
      if (_error case final e?) ErrorLine(describeError(l, e)),
    ]);
  }
}

/// One level of a list where one is chosen: its name and its one line (the trust levels here, the closeness levels in
/// closeness_picker.dart).
class LevelRow extends StatelessWidget {
  const LevelRow(
      {super.key,
      required this.name,
      required this.line,
      required this.selected,
      required this.busy,
      this.onTap,
      this.danger = false});
  final String name;
  final String line;
  final bool selected;
  final bool busy;
  final VoidCallback? onTap;

  /// A level that cuts the contact off (Blocked): its name is in the danger color once chosen.
  final bool danger;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: selected ? null : onTap,
        borderRadius: BorderRadius.circular(XRadius.m),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(children: [
            SizedBox(
              width: 32,
              child: busy
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                      size: 20, color: selected ? XColors.accent : XColors.textMute),
            ),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(name,
                    style: XText.body.copyWith(
                        fontWeight: selected ? FontWeight.w600 : null,
                        color: danger && selected ? XColors.danger : null)),
                Text(line, style: XText.meta.copyWith(color: XColors.textDim)),
              ]),
            ),
          ]),
        ),
      );
}
