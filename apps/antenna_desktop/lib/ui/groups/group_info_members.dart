// SPDX-License-Identifier: AGPL-3.0-only
// The members part of a group's info (group_info.dart): a member's row with its role and the admin's actions (several
// admins, D-197), the confirmation before a step that cannot be undone, and the page that picks contacts to add.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/person_avatar.dart';
import 'group_text.dart';
import 'new_group.dart';

/// Asks before a step that cannot be undone from here; `true` when the owner confirmed.
Future<bool> confirmGroupAction(BuildContext context, String question, String action) async =>
    await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        content: Text(question, style: XText.body.copyWith(fontSize: XType.h3)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: Text(d.l.commonCancel)),
          FilledButton(
            key: const Key('group-confirm'),
            style: FilledButton.styleFrom(backgroundColor: XColors.danger),
            onPressed: () => Navigator.pop(d, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

/// One member with its role ("Creator", "Admin", "not in your contacts"); an admin taps another member for the
/// actions (D-197): make or unmake an admin, remove from the group. The creator is always an admin and stays in.
class GroupMemberTile extends StatelessWidget {
  const GroupMemberTile(this.g, this.mem, {super.key, this.sheet = false});
  final GroupInfo g;
  final GroupMember mem;

  /// The phone's sheet: the role on the right, as Signal's.
  final bool sheet;

  /// An admin acts on anyone but itself and the creator, while it is in the group.
  bool get _actions => g.admin && g.isMember && !mem.you && !mem.creator;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final name = groupMemberName(l, you: mem.you, contact: mem.contact);
    final role = mem.creator
        ? Text(l.groupCreator, key: const Key('group-member-creator'), style: XText.bodyDim.copyWith(fontSize: XType.body))
        : mem.admin
            ? Text(l.groupAdmin, key: const Key('group-member-admin'), style: XText.bodyDim.copyWith(fontSize: XType.body))
            : null;
    final stranger = !mem.you && mem.contact == null;
    return ListTile(
      key: Key('group-member-${mem.memberId.substring(0, 8)}'),
      contentPadding: sheet ? null : const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      leading: PersonAvatar.link(mem.linkId, name: name, size: sheet ? 40 : 44),
      title: Text(name, style: XText.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: stranger ? Text(l.groupNotContact, style: XText.bodyDim.copyWith(fontSize: XType.body)) : null,
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        ?role,
        if (_actions) Icon(Icons.chevron_right_rounded, color: XColors.textDim),
      ]),
      onTap: _actions ? () => unawaited(_act(context, name)) : null,
    );
  }

  /// The admin's actions on this member, as WhatsApp's sheet over a member.
  Future<void> _act(BuildContext context, String name) async {
    final l = context.l;
    final id = mem.memberId.substring(0, 8);
    final picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: XColors.bg1,
      showDragHandle: true,
      builder: (s) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(name, textAlign: TextAlign.center, style: XText.h2),
          ),
          ListTile(
            key: Key(mem.admin ? 'group-member-dismiss-admin' : 'group-member-make-admin'),
            leading: Icon(mem.admin ? Icons.remove_moderator_outlined : Icons.add_moderator_outlined,
                color: XColors.accent),
            title: Text(mem.admin ? l.groupDismissAdmin : l.groupMakeAdmin, style: XText.title),
            onTap: () => Navigator.pop(s, 'admin'),
          ),
          ListTile(
            key: Key('group-remove-$id'),
            leading: Icon(Icons.person_remove_outlined, color: XColors.danger),
            title: Text(l.groupRemove, style: XText.title.copyWith(color: XColors.danger)),
            onTap: () => Navigator.pop(s, 'remove'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (!context.mounted) return;
    switch (picked) {
      case 'admin':
        await _setAdmin(context, !mem.admin);
      case 'remove':
        await _remove(context, name);
    }
  }

  Future<void> _setAdmin(BuildContext context, bool admin) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await m.setGroupAdmin(g.groupId, mem.memberId, admin: admin);
    } on XControlException catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(l.groupActionFailed(e.message))));
    }
  }

  Future<void> _remove(BuildContext context, String name) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final ok = await confirmGroupAction(context, l.groupRemoveConfirm(name), l.groupRemove);
    if (!ok) return;
    try {
      await m.removeFromGroup(g.groupId, mem.memberId);
    } on XControlException catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(l.groupActionFailed(e.message))));
    }
  }
}

class GroupAddMembersPage extends StatefulWidget {
  const GroupAddMembersPage({super.key, required this.exclude});
  final Set<String> exclude;

  @override
  State<GroupAddMembersPage> createState() => _GroupAddMembersPageState();
}

class _GroupAddMembersPageState extends State<GroupAddMembersPage> {
  final Set<String> _picked = {};

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Scaffold(
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.groupAddMembers)),
      body: SafeArea(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(
            child: GroupContactPicker(picked: _picked, exclude: widget.exclude, onChanged: () => setState(() {})),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: FilledButton(
              key: const Key('group-add-done'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: _picked.isEmpty ? null : () => Navigator.pop(context, _picked),
              child: Text(l.groupInvite, style: const TextStyle(fontSize: XType.h3, fontWeight: FontWeight.w600)),
            ),
          ),
        ]),
      ),
    );
  }
}
