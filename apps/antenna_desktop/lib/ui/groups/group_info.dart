// SPDX-License-Identifier: AGPL-3.0-only
// A group's info (GROUPS.md §7), as Signal's and WhatsApp's group info: its picture and name, "Photos and videos", the
// members with "you", "Creator", "Admin" and "not in your contacts", then Mute, Leave and Block. The phone's sheet is
// Signal's: the member count under the name, the round Mute button, All media with four thumbnails, the requests to
// join under the link, and Notifications in the settings card. Any admin renames the
// group, changes its photo (D-175: tap the picture or the pencil), makes and unmakes admins and removes members (tap a
// member, D-197); only the creator (the group's sequencer) adds people, from the contacts or with a link (D-155).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/chat_media.dart' show FileLook, fileLookOf;
import '../contact/profile_parts.dart';
import '../contacts/requests.dart' show openRequests;
import '../phone/phone_tab_bar.dart' show GlassCapsule;
import '../widgets/experimental_tag.dart';
import '../widgets/sheet_close.dart';
import 'group_info_actions.dart';
import 'group_info_members.dart';
import 'group_media.dart';
import 'group_photo.dart';
import 'group_rows.dart';
import 'group_text.dart';

/// The phone: a full-height sheet as Signal's (✕ top left, Edit top right for the admin, cards); a computer: a page.
Future<void> showGroupInfo(BuildContext context, String groupId) => AppScope.read(context).phone
    ? showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: XColors.bg0,
        builder: (sheet) =>
            SizedBox(height: MediaQuery.sizeOf(sheet).height, child: GroupInfoPage(groupId, sheet: true)),
      )
    : Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => GroupInfoPage(groupId)));

class GroupInfoPage extends StatelessWidget {
  const GroupInfoPage(this.groupId, {super.key, this.sheet = false});
  final String groupId;

  /// The phone's sheet: its own top bar and inset cards.
  final bool sheet;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final g = m.groupById(groupId);
    if (sheet) return _sheet(context, g);
    return Scaffold(
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.groupInfoTitle)),
      body: g == null
          ? const SizedBox.shrink()
          : SafeArea(
              child: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
                Center(child: _Picture(g)),
                const SizedBox(height: 12),
                _Name(g),
                const SizedBox(height: 4),
                Text(
                  g.isMember ? l.groupMembersCount(g.members.length) : groupStateWords(l, g),
                  textAlign: TextAlign.center,
                  style: XText.body.copyWith(color: XColors.textDim),
                ),
                const SizedBox(height: 8),
                const Center(child: FittedBox(fit: BoxFit.scaleDown, child: ExperimentalTag())),
                const SizedBox(height: 16),
                ..._sections(context, g),
              ]),
            ),
    );
  }

  /// The phone's sheet: ✕ and Edit in glass, the picture and the name, then the same cards as the page.
  Widget _sheet(BuildContext context, GroupInfo? g) {
    final l = context.l;
    final admin = g != null && g.admin && g.isMember;
    return Material(
      key: const Key('group-info-sheet'),
      color: XColors.bg0,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          child: Row(children: [
            GlassCapsule(
              child: IconButton(
                key: const Key('group-info-close'),
                tooltip: l.commonClose,
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded),
              ),
            ),
            const Spacer(),
            if (admin)
              GlassCapsule(
                child: TextButton(
                  key: const Key('group-info-edit'),
                  onPressed: () => unawaited(_Name(g).rename(context)),
                  child: Text(l.commonEdit, style: const TextStyle(fontWeight: FontWeight.w600)),
                ),
              ),
          ]),
        ),
        if (g != null)
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Center(child: _Picture(g)),
                const SizedBox(height: 12),
                Text(g.name,
                    key: const Key('group-info-name'),
                    textAlign: TextAlign.center,
                    style: XText.h2.copyWith(fontWeight: FontWeight.w700)),
                // The grey line under the name, as Signal's: how many are in it, or why I am not
                const SizedBox(height: 4),
                Text(g.isMember ? l.groupMembersCount(g.members.length) : groupStateWords(l, g),
                    key: const Key('group-info-subtitle'), textAlign: TextAlign.center, style: XText.bodyDim),
                if (g.isMember) ...[
                  const SizedBox(height: 16),
                  // Round buttons as Signal's (Video, Mute, Search): only what works for a group today, Mute
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    ProfileRoundButton(
                        'group-mute',
                        g.muted ? Icons.notifications_off_outlined : Icons.notifications_none_rounded,
                        g.muted ? l.chatActionUnmute : l.chatActionMute,
                        () => unawaited(setGroupMute(context, g, !g.muted))),
                  ]),
                ],
                const SizedBox(height: 8),
                ..._sections(context, g),
              ]),
            ),
          ),
      ]),
    );
  }

  /// The cards under the picture, the same on the page and the sheet: the photos and videos; the members (Add members
  /// for the creator, each with its role); the link to join (the creator); Mute; Leave and Block.
  List<Widget> _sections(BuildContext context, GroupInfo g) {
    final l = context.l;
    return [
      const SizedBox(height: 16),
      sheet ? _MediaCard(g) : _MediaEntry(g),
      if (g.isMember) ...[
        const SizedBox(height: 24),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(l.groupMembersCount(g.members.length),
              key: const Key('group-info-members-title'), style: XText.title.copyWith(fontWeight: FontWeight.w600)),
        ),
        _Card(key: const Key('group-info-members'), sheet: sheet, children: [
          if (g.sequencer)
            ListTile(
              key: const Key('group-add-members'),
              leading: Icon(Icons.person_add_alt_1_outlined, color: XColors.accent),
              title: Text(l.groupAddMembers, style: XText.title.copyWith(color: XColors.accent)),
              onTap: () => unawaited(_addMembers(context, g)),
            ),
          for (final mem in _ordered(g.members)) GroupMemberTile(g, mem, sheet: sheet),
        ]),
        if (!g.sequencer)
          Padding(
            key: const Key('group-info-who-adds'),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(l.groupOnlyCreatorAdds(_creatorName(l, g)), style: XText.bodyDim.copyWith(fontSize: XType.body)),
          ),
        if (g.sequencer) ...[
          const SizedBox(height: 24),
          _Card(key: const Key('group-info-link'), sheet: sheet, children: [
            GroupLinkTile(g),
            if (_joinRequests(context, g) case final n when n > 0)
              ProfileRow('group-join-requests', Icons.how_to_reg_outlined, l.groupJoinRequests,
                  () => unawaited(openRequests(context, groupId: g.groupId)),
                  value: '$n'),
          ]),
        ],
        const SizedBox(height: 24),
        // The sheet mutes with its round button; its card says what the notifications are, as Signal's
        _Card(key: const Key('group-info-settings'), sheet: sheet, children: [
          if (sheet)
            ProfileRow('group-notifications', Icons.notifications_none_rounded, l.chatMenuNotifications,
                () => unawaited(_notifications(context, g)),
                value: g.muted ? l.chatNotifyOff : null)
          else
            GroupMuteTile(g),
        ]),
      ],
      if (g.blocked)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
          child: Text(l.groupBlockedNote,
              key: const Key('group-info-blocked'),
              textAlign: TextAlign.center,
              style: XText.bodyDim.copyWith(fontSize: XType.body)),
        ),
      const SizedBox(height: 24),
      _Card(key: const Key('group-info-danger'), sheet: sheet, children: [
        if (g.isMember)
          ListTile(
            key: const Key('group-leave'),
            leading: Icon(Icons.logout_rounded, color: XColors.danger),
            title: Text(l.groupLeave, style: XText.title.copyWith(color: XColors.danger)),
            onTap: () => unawaited(_leave(context, g)),
          ),
        GroupBlockTile(g),
      ]),
    ];
  }

  /// Message requests that came through this group's link (D-197): accepted, the person is invited.
  static int _joinRequests(BuildContext context, GroupInfo g) =>
      AppScope.of(context).requests.where((r) => r.group?.groupId == g.groupId).length;

  /// Notifications: every message, or none (the group's mute, kept by the daemon).
  static Future<void> _notifications(BuildContext context, GroupInfo g) async {
    final l = context.l;
    final pick = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: XColors.bg1,
      builder: (sheet) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final (muted, label) in [(false, l.chatNotifyAll), (true, l.chatNotifyOff)])
            ListTile(
              key: Key('group-notify-${muted ? 'off' : 'all'}'),
              title: Text(label, style: XText.title),
              trailing: muted == g.muted ? Icon(Icons.check_rounded, color: XColors.accent) : null,
              onTap: () => Navigator.pop(sheet, muted),
            ),
          const SheetCancelTile(),
        ]),
      ),
    );
    if (pick != null && pick != g.muted && context.mounted) await setGroupMute(context, g, pick);
  }

  /// You first, then the creator, the other admins, then the others in the daemon's order.
  static List<GroupMember> _ordered(List<GroupMember> ms) => [
        ...ms.where((m) => m.you),
        ...ms.where((m) => !m.you && m.creator),
        ...ms.where((m) => !m.you && !m.creator && m.admin),
        ...ms.where((m) => !m.you && !m.creator && !m.admin),
      ];

  static String _creatorName(AppLocalizations l, GroupInfo g) {
    for (final m in g.members) {
      if (m.sequencer) return groupMemberName(l, you: m.you, contact: m.contact);
    }
    return l.groupSomeone;
  }

  static Future<void> _addMembers(BuildContext context, GroupInfo g) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final inGroup = {for (final mem in g.members) if (mem.linkId != null) mem.linkId!};
    final picked = await Navigator.of(context).push<Set<String>>(
      MaterialPageRoute(builder: (_) => GroupAddMembersPage(exclude: inGroup)),
    );
    if (picked == null || picked.isEmpty) return;
    final failed = await m.inviteToGroup(g.groupId, picked.toList());
    if (failed.isEmpty) {
      messenger?.showSnackBar(SnackBar(content: Text(l.groupInvitesSent(picked.length))));
    } else {
      final who = [
        for (final e in failed.entries) '${m.contactById(e.key)?.label ?? e.key}: ${groupInviteError(l, e.value)}',
      ].join('\n');
      messenger?.showSnackBar(SnackBar(content: Text(l.groupInviteFailed(who)), duration: const Duration(seconds: 8)));
    }
  }

  static Future<void> _leave(BuildContext context, GroupInfo g) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final ok = await confirmGroupAction(context, l.groupLeaveConfirm(g.name), l.groupLeave);
    if (!ok) return;
    try {
      await m.leaveGroup(g.groupId);
    } on XControlException catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(l.groupActionFailed(e.message))));
    }
  }
}

/// The group's picture; the admin taps it to choose or remove the photo.
class _Picture extends StatelessWidget {
  const _Picture(this.g);
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final avatar = GroupAvatar(g.name, size: 96, picture: AppScope.of(context).groupPicture(g.photo));
    if (!(g.admin && g.isMember)) return avatar;
    return Semantics(
      button: true,
      label: context.l.groupPhotoTitle,
      child: InkWell(
        key: const Key('group-info-photo'),
        customBorder: const CircleBorder(),
        onTap: () => unawaited(showGroupPhotoSheet(context, g)),
        child: Stack(clipBehavior: Clip.none, children: [
          avatar,
          Positioned(
            left: -2,
            bottom: -2,
            child: Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(color: XColors.accent, shape: BoxShape.circle),
              child: const Icon(Icons.photo_camera_outlined, size: 18, color: Colors.white),
            ),
          ),
        ]),
      ),
    );
  }
}

/// The group's name; the admin's pencil beside it renames the group.
class _Name extends StatelessWidget {
  const _Name(this.g);
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final text = Text(g.name, key: const Key('group-info-name'), textAlign: TextAlign.center, style: XText.h1);
    if (!(g.admin && g.isMember)) return text;
    return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      const SizedBox(width: 40),
      Flexible(child: text),
      IconButton(
        key: const Key('group-info-rename'),
        tooltip: context.l.groupRename,
        icon: Icon(Icons.edit_outlined, color: XColors.accent),
        onPressed: () => unawaited(rename(context)),
      ),
    ]);
  }

  Future<void> rename(BuildContext context) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final name = await askGroupName(context, g.name);
    if (name == null) return;
    try {
      await m.renameGroup(g.groupId, name);
    } on XControlException catch (e) {
      messenger?.showSnackBar(SnackBar(
        content: Text(e.code == XErrorCode.badRequest ? l.groupNameInvalid : l.groupActionFailed(e.message)),
      ));
    }
  }
}

/// The sheet's All media, as Signal's: the row, then the four newest photos and videos.
class _MediaCard extends StatelessWidget {
  const _MediaCard(this.g);
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final files = m.groupMedia(g.groupId);
    final gallery = [for (final f in files.reversed) if (fileLookOf(m, f) == FileLook.picture) f];
    return _Card(key: const Key('group-info-all-media'), children: [
      ProfileRow('group-info-media', Icons.perm_media_outlined, l.cardAllMedia,
          () => unawaited(showGroupMedia(context, g.groupId)),
          value: files.isEmpty ? null : l.cardSeeAll),
      if (files.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: LayoutBuilder(builder: (context, box) {
            const gap = 4.0;
            final side = (box.maxWidth - gap * 3) / 4;
            return Row(key: const Key('group-media-thumbs'), children: [
              for (final (i, f) in files.take(4).indexed) ...[
                if (i > 0) const SizedBox(width: gap),
                MediaSquare(f, side: side, gallery: gallery, m: m),
              ],
            ]);
          }),
        ),
    ]);
  }
}

class _MediaEntry extends StatelessWidget {
  const _MediaEntry(this.g);
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final n = AppScope.of(context).groupMedia(g.groupId).length;
    return Material(
      color: XColors.bg2,
      borderRadius: BorderRadius.circular(XRadius.l),
      child: ListTile(
        key: const Key('group-info-media'),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(XRadius.l)),
        leading: Icon(Icons.photo_library_outlined, color: XColors.accent),
        title: Text(context.l.groupMediaTitle, style: XText.title),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (n > 0) Text('$n', style: XText.body.copyWith(color: XColors.textDim)),
          const Icon(Icons.chevron_right),
        ]),
        onTap: () => unawaited(showGroupMedia(context, g.groupId)),
      ),
    );
  }
}

/// An inset-grouped card, as iOS Settings has.
class _Card extends StatelessWidget {
  const _Card({super.key, required this.children, this.sheet = true});
  final List<Widget> children;

  /// On the phone's sheet (a darker ground) the card is one step lighter; on the computer's page, two.
  final bool sheet;

  @override
  Widget build(BuildContext context) => Material(
        color: sheet ? XColors.bg1 : XColors.bg2,
        borderRadius: BorderRadius.circular(XRadius.l),
        clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final (i, w) in children.indexed) ...[
            if (i > 0) Divider(height: 1, indent: 64, color: XColors.line),
            w,
          ],
        ]),
      );
}
