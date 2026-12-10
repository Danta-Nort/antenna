// SPDX-License-Identifier: AGPL-3.0-only
// Groups in the chat list (GROUPS.md §7), next to the one-to-one chats: a row per group with its picture (its photo, or
// the name's initials, with a group mark), its name, its latest message with the author and its unread count; an invitation with
// Join and Decline right in the row, as WhatsApp and Signal show one; and "New group" on top. The rows follow the
// list's search and its Unread filter. Nothing shows on a daemon without groups.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/chat_rows.dart' show groupRowId;
import '../../state/format.dart';
import '../../state/pictures.dart' show ShownPicture;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../home/chat_peek.dart';
import '../home/chat_row_actions.dart';
import '../home/contact_list.dart' show OpenChatScope;
import '../home/row_selection.dart';
import '../widgets/badges.dart';
import 'group_chat.dart';
import 'group_text.dart';
import 'new_group.dart';

/// A group's picture: the photo its admin set (as this node rebuilt it, D-175) or its name's initials, on a circle with
/// a small group mark, so a group never reads as a person.
class GroupAvatar extends StatelessWidget {
  const GroupAvatar(this.name, {super.key, this.size = 48, this.picture});
  final String name;
  final double size;

  /// The group's photo once the window has its bytes; `null` keeps the initials.
  final ShownPicture? picture;

  @override
  Widget build(BuildContext context) {
    final mark = (size * 0.42).clamp(14.0, 40.0);
    return SizedBox(
      width: size,
      height: size,
      child: Stack(clipBehavior: Clip.none, children: [
        XAvatar(name, size: size, picture: picture),
        Positioned(
          right: -2,
          bottom: -2,
          child: Container(
            width: mark,
            height: mark,
            decoration: BoxDecoration(
              color: XColors.bg1,
              shape: BoxShape.circle,
              border: Border.all(color: XColors.line),
            ),
            child: Icon(Icons.group_rounded, size: mark * 0.7, color: XColors.textDim),
          ),
        ),
      ]),
    );
  }
}

/// Where tapping a group goes instead of opening it: the Share sheet's "Send to…" picks a group this way.
class GroupPickScope extends InheritedWidget {
  const GroupPickScope({super.key, required this.onPick, required super.child});
  final void Function(String groupId) onPick;

  static void Function(String groupId)? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<GroupPickScope>()?.onPick;

  @override
  bool updateShouldNotify(GroupPickScope old) => false;
}

/// Opens group [id]: on its own screen where the list and the conversation are separate screens (a phone), in the
/// conversation's place otherwise.
void openGroupChat(BuildContext context, String id) {
  final pick = GroupPickScope.maybeOf(context);
  if (pick != null) {
    pick(id);
    return;
  }
  final m = AppScope.read(context)..openGroup(id);
  if (OpenChatScope.maybeOf(context) != null) {
    unawaited(Navigator.of(context)
        .push(MaterialPageRoute<void>(
            settings: RouteSettings(name: groupChatRouteName, arguments: id), builder: (_) => GroupChatPage(id)))
        .whenComplete(() {
      if (m.openGroupId == id) m.openGroup(null);
    }));
  }
}

/// The groups section of the chat list. [query]: the list's search; [unreadOnly]: its Unread filter; [hidden]: a filter
/// groups have nothing for (Queued). With folders (D-230): [only] keeps the groups of the folder shown (by row ID),
/// [newGroup] offers "New group" (All and People), and [pinnedAbove] says the phone's pinned groups are drawn above the
/// list (All) rather than here.
class GroupRows extends StatelessWidget {
  const GroupRows(
      {super.key,
      this.query = '',
      this.unreadOnly = false,
      this.hidden = false,
      this.only,
      this.newGroup = true,
      this.pinnedAbove = true});
  final String query;
  final bool unreadOnly;
  final bool hidden;
  final bool Function(String row)? only;
  final bool newGroup;
  final bool pinnedAbove;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (m.groupsSupported != true || hidden) return const SizedBox.shrink();
    final q = query.trim().toLowerCase();
    final pick = GroupPickScope.maybeOf(context) != null;
    // The phone's pinned and archived groups are shown on top and behind the Archived row (contact_list.dart)
    final ordered = m.phone && !pick && q.isEmpty && !unreadOnly;
    final rows = [
      for (final g in m.listedGroups)
        if (!(m.phone && m.isRowHidden(groupRowId(g.groupId))) &&
            !(ordered &&
                ((pinnedAbove && m.isRowPinned(groupRowId(g.groupId))) || m.isRowArchived(groupRowId(g.groupId)))) &&
            (only == null || only!(groupRowId(g.groupId))) &&
            (q.isEmpty || g.name.toLowerCase().contains(q)) &&
            (!unreadOnly || m.groupUnread(g.groupId) > 0 || m.openGroupId == g.groupId) &&
            // Only groups one can write to are share targets
            (!pick || g.isMember))
          g,
    ];
    final newGroup = this.newGroup && q.isEmpty && !unreadOnly && !pick && m.contacts.isNotEmpty;
    if (rows.isEmpty && !newGroup) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final g in rows) g.isInvited ? GroupInvitationTile(g) : GroupTile(g),
      if (newGroup) const _NewGroupTile(),
      const SizedBox(height: 4),
    ]);
  }
}

class _NewGroupTile extends StatelessWidget {
  const _NewGroupTile();

  @override
  Widget build(BuildContext context) => InkWell(
        key: const Key('group-new'),
        borderRadius: BorderRadius.circular(XRadius.l),
        onTap: () => unawaited(showNewGroup(context)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
          child: Row(children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(color: XColors.accentSoft, shape: BoxShape.circle),
              child: Icon(Icons.group_add_outlined, color: XColors.accent),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(context.l.groupNew, style: XText.title.copyWith(color: XColors.accent))),
          ]),
        ),
      );
}

/// A group's row.
class GroupTile extends StatelessWidget {
  const GroupTile(this.g, {super.key});
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final last = m.lastLineOf(g.groupId);
    final unread = m.groupUnread(g.groupId);
    final selected = m.openGroupId == g.groupId && rowShowsSelection(context);
    final String preview;
    if (g.status == GroupStatus.joining) {
      preview = l.groupJoining;
    } else if (last == null) {
      preview = g.hasLeft ? l.groupLeftNote : l.groupMembersCount(g.members.length);
    } else {
      preview = groupPreview(l, last);
    }
    final target = ChatRowTarget.group(g);
    final rowsMode = m.phone && GroupPickScope.maybeOf(context) == null;
    final tile = Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: InkWell(
        key: Key('group-${g.name}'),
        borderRadius: BorderRadius.circular(XRadius.l),
        onTap: () => openGroupChat(context, g.groupId),
        // The phone: iOS's context menu with a preview of the conversation (chat_peek.dart)
        onLongPress: rowsMode
            ? () => unawaited(showChatPeek(context, target, open: () => openGroupChat(context, g.groupId)))
            : null,
        child: AnimatedContainer(
          duration: XMotion.fast,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: selected ? XColors.accentSoft : null,
            borderRadius: BorderRadius.circular(XRadius.l),
          ),
          child: Row(children: [
            GroupAvatar(g.name, picture: m.groupPicture(g.photo)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(
                    child: Text(g.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title),
                  ),
                  if (rowsMode) ...[const SizedBox(width: 8), ChatRowMarks(target)],
                  if (last != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      shortStamp(l, last.at, m.now()),
                      style: XText.meta.copyWith(color: unread > 0 ? XColors.accent : XColors.textMute),
                    ),
                  ],
                ]),
                const SizedBox(height: 2),
                Row(children: [
                  Expanded(
                    child: Text(
                      preview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: XText.body.copyWith(color: XColors.textDim),
                    ),
                  ),
                  if (unread > 0) ...[const SizedBox(width: 8), CountBubble(unread)],
                ]),
              ]),
            ),
          ]),
        ),
      ),
    );
    return rowsMode ? ChatRowSwipe(target, child: tile) : tile;
  }
}

/// An invitation to a group: who invites, and Join or Decline in the row.
class GroupInvitationTile extends StatefulWidget {
  const GroupInvitationTile(this.g, {super.key});
  final GroupInfo g;

  @override
  State<GroupInvitationTile> createState() => _GroupInvitationTileState();
}

class _GroupInvitationTileState extends State<GroupInvitationTile> {
  bool _busy = false;

  Future<void> _answer(bool join) async {
    final m = AppScope.read(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final l = context.l;
    setState(() => _busy = true);
    try {
      join ? await m.acceptGroup(widget.g.groupId) : await m.declineGroup(widget.g.groupId);
    } on XControlException catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(l.groupActionFailed(e.message))));
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final g = widget.g;
    return Container(
      key: Key('group-invitation-${g.name}'),
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: XColors.accentSoft,
        borderRadius: BorderRadius.circular(XRadius.l),
        border: Border.all(color: XColors.accentLine),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          GroupAvatar(g.name),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(g.name, style: XText.title),
              const SizedBox(height: 2),
              Text(l.groupInvitedBy(g.invitedBy ?? l.groupSomeone), style: XText.body.copyWith(color: XColors.textDim)),
              // Another contact's invitation claimed the same group: the owner sees both before joining
              if (g.alsoInvitedBy.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  l.groupInviteConflict(g.alsoInvitedBy.join(', ')),
                  key: const Key('group-invite-conflict'),
                  style: XText.body.copyWith(color: XColors.warn),
                ),
              ],
            ]),
          ),
        ]),
        const SizedBox(height: 12),
        Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 8, children: [
          TextButton(
            key: const Key('group-decline'),
            onPressed: _busy ? null : () => unawaited(_answer(false)),
            child: Text(l.groupDecline),
          ),
          FilledButton(
            key: const Key('group-accept'),
            onPressed: _busy ? null : () => unawaited(_answer(true)),
            child: Text(l.groupJoin),
          ),
        ]),
      ]),
    );
  }
}
