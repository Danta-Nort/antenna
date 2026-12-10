// SPDX-License-Identifier: AGPL-3.0-only
// The owner's rows of a group's info (D-197), as WhatsApp's and Signal's group info end: a link to join (the creator,
// who is the only one who adds people, D-155), Mute, Leave, and Block. The link is an ordinary contact invite link
// (CONTACTS §4.1) that the daemon remembers was for this group: once the owner accepts the person's request, the daemon
// invites them, and they accept the invitation like any other. Block leaves the group and refuses its invitations.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/contact_share.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../contacts/contacts_text.dart';
import '../security/owner_confirm.dart';
import '../widgets/live_qr.dart';
import 'group_info_members.dart';

/// "Invite with a link": the owner confirms (password or Touch ID, as for any invite), then sees the link and its QR.
class GroupLinkTile extends StatelessWidget {
  const GroupLinkTile(this.g, {super.key});
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return ListTile(
      key: const Key('group-invite-link'),
      leading: Icon(Icons.link_rounded, color: XColors.accent),
      title: Text(l.groupInviteLink, style: XText.title.copyWith(color: XColors.accent)),
      subtitle: Text(l.groupInviteLinkHint, style: XText.bodyDim.copyWith(fontSize: XType.body)),
      onTap: () => unawaited(_make(context)),
    );
  }

  Future<void> _make(BuildContext context) async {
    final m = AppScope.read(context);
    final l = context.l;
    InviteInfo? invite;
    final (done, err) = await confirmOwner(
      context,
      action: l.groupInviteLinkAction,
      cli: 'antenna invite --kind link --group ${g.groupId.substring(0, 8)}',
      run: (auth) async {
        final (i, e) = await m.createInvite(InviteKind.link, auth: auth, group: g.groupId);
        invite = i;
        return e;
      },
    );
    if (!context.mounted) return;
    if (err != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(describeContactsError(l, err))));
      return;
    }
    final link = invite?.link;
    if (!done || link == null || link.isEmpty) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: XColors.bg1,
      builder: (_) => GroupLinkView(name: g.name, link: link),
    );
  }
}

/// A link to join, to show in person (the QR) or to send (Share, Copy).
class GroupLinkView extends StatelessWidget {
  const GroupLinkView({super.key, required this.name, required this.link});
  final String name;
  final String link;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final side = (MediaQuery.sizeOf(context).width - 96).clamp(160.0, 280.0);
    return SingleChildScrollView(
      key: const Key('group-link-view'),
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(l.groupLinkTitle(name), textAlign: TextAlign.center, style: XText.h2),
        const SizedBox(height: 16),
        Center(child: LiveQrCard(data: link, width: side)),
        const SizedBox(height: 16),
        SelectableText(link, key: const Key('group-link-text'), textAlign: TextAlign.center, style: XText.body),
        const SizedBox(height: 8),
        Text(l.groupLinkOnce, textAlign: TextAlign.center, style: XText.bodyDim.copyWith(fontSize: XType.body)),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const Key('group-link-share'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          icon: const Icon(Icons.ios_share_rounded),
          label: Text(l.groupLinkShare, style: XText.title.copyWith(color: Colors.white)),
          onPressed: () => unawaited(_share(context)),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('group-link-copy'),
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          icon: const Icon(Icons.copy_rounded),
          label: Text(l.groupLinkCopy, style: XText.title),
          onPressed: () => unawaited(_copy(context)),
        ),
      ]),
    );
  }

  Future<void> _share(BuildContext context) async {
    final shared = await TextSharer.instance?.share(context.l.groupLinkShareText(name, link)) ?? false;
    if (!shared && context.mounted) await _copy(context);
  }

  Future<void> _copy(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final done = context.l.groupLinkCopied;
    await Clipboard.setData(ClipboardData(text: link));
    messenger?.showSnackBar(SnackBar(key: const Key('group-link-copied'), content: Text(done)));
  }
}

/// Mute: the owner's wish for the group's notifications, kept by the daemon.
class GroupMuteTile extends StatelessWidget {
  const GroupMuteTile(this.g, {super.key});
  final GroupInfo g;

  @override
  Widget build(BuildContext context) => SwitchListTile(
        key: const Key('group-mute'),
        secondary: Icon(g.muted ? Icons.notifications_off_outlined : Icons.notifications_none_rounded,
            color: XColors.textDim),
        title: Text(context.l.groupMute, style: XText.title),
        value: g.muted,
        onChanged: (v) => unawaited(setGroupMute(context, g, v)),
      );
}

/// Mutes or unmutes [g] (the switch of the computer's page, the round button and the row of the phone's sheet).
Future<void> setGroupMute(BuildContext context, GroupInfo g, bool muted) async {
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await m.setGroupMuted(g.groupId, muted);
  } on XControlException catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text(l.groupActionFailed(e.message))));
  }
}

/// Block (with a confirmation that says what it does) or, on a blocked group, Unblock.
class GroupBlockTile extends StatelessWidget {
  const GroupBlockTile(this.g, {super.key});
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    if (g.blocked) {
      return ListTile(
        key: const Key('group-unblock'),
        leading: Icon(Icons.lock_open_rounded, color: XColors.accent),
        title: Text(l.groupUnblock, style: XText.title.copyWith(color: XColors.accent)),
        onTap: () => unawaited(_set(context, false)),
      );
    }
    return ListTile(
      key: const Key('group-block'),
      leading: Icon(Icons.block_rounded, color: XColors.danger),
      title: Text(l.groupBlock, style: XText.title.copyWith(color: XColors.danger)),
      onTap: () => unawaited(_block(context)),
    );
  }

  Future<void> _block(BuildContext context) async {
    final l = context.l;
    final ok = await confirmGroupAction(context, l.groupBlockConfirm(g.name), l.groupBlock);
    if (ok && context.mounted) await _set(context, true);
  }

  Future<void> _set(BuildContext context, bool blocked) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await m.setGroupBlocked(g.groupId, blocked);
    } on XControlException catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(l.groupActionFailed(e.message))));
    }
  }
}
