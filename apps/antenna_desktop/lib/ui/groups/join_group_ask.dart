// SPDX-License-Identifier: AGPL-3.0-only
// "Join group X?" (D-197 as amended 2026-12-07): an invitation that came as the group of a link the owner opened is
// asked about at once, with the group's name, who invites and how many members the invitation says, and one tap to
// join, as Telegram's and WhatsApp's group links ask. Nothing joins without that tap: the daemon stores the invitation
// as an ordinary one, so Decline, or closing the question, leaves the choice in the list (and the next start of the
// app asks again). The window and the phone wrap their home screen in [JoinGroupAsk].

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/dialog_shell.dart';
import 'group_rows.dart' show GroupAvatar;

/// Asks about the next invitation that came by a link ([GroupsMixin.groupToAsk]) once the frame is drawn.
class JoinGroupAsk extends StatefulWidget {
  const JoinGroupAsk({super.key, required this.child});
  final Widget child;

  @override
  State<JoinGroupAsk> createState() => _JoinGroupAskState();
}

class _JoinGroupAskState extends State<JoinGroupAsk> {
  AppModel? _model;
  bool _asking = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final m = AppScope.read(context);
    if (!identical(m, _model)) {
      _model?.removeListener(_check);
      _model = m..addListener(_check);
      _check();
    }
  }

  @override
  void dispose() {
    _model?.removeListener(_check);
    super.dispose();
  }

  void _check() {
    final m = _model;
    if (_asking || m == null || !mounted || m.phase != Phase.unlocked) return;
    final g = m.groupToAsk;
    if (g == null) return;
    _asking = true;
    m.groupAsked(g.groupId);
    // Not from inside a notification of the model: the question opens after the frame
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (mounted) await showXDialog<void>(context, (_) => JoinGroupDialog(g));
      _asking = false;
      if (mounted) _check();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The question: the group's picture and name, who invites, the member count; Decline and Join.
class JoinGroupDialog extends StatefulWidget {
  const JoinGroupDialog(this.g, {super.key});
  final GroupInfo g;

  @override
  State<JoinGroupDialog> createState() => _JoinGroupDialogState();
}

class _JoinGroupDialogState extends State<JoinGroupDialog> {
  bool _busy = false;
  String? _error;

  Future<void> _answer(bool join) async {
    final m = AppScope.read(context);
    final l = context.l;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      join ? await m.acceptGroup(widget.g.groupId) : await m.declineGroup(widget.g.groupId);
      if (mounted) Navigator.pop(context);
    } on XControlException catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = l.groupActionFailed(e.message);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final g = widget.g;
    return XDialogShell(
      key: const Key('join-group-ask'),
      title: l.groupJoinAskTitle(g.name),
      leading: GroupAvatar(g.name, size: 40),
      width: 440,
      onClose: _busy ? null : () => Navigator.pop(context),
      actions: [
        TextButton(
          key: const Key('join-group-ask-decline'),
          onPressed: _busy ? null : () => unawaited(_answer(false)),
          child: Text(l.groupDecline),
        ),
        FilledButton(
          key: const Key('join-group-ask-join'),
          onPressed: _busy ? null : () => unawaited(_answer(true)),
          child: Text(l.groupJoin),
        ),
      ],
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        if (g.invitedMembers > 0)
          Text(l.groupMembersCount(g.invitedMembers), key: const Key('join-group-ask-members'), style: XText.body),
        const SizedBox(height: 4),
        Text(l.groupInvitedBy(g.invitedBy ?? l.groupSomeone), style: XText.body.copyWith(color: XColors.textDim)),
        if (g.alsoInvitedBy.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(l.groupInviteConflict(g.alsoInvitedBy.join(', ')), style: XText.body.copyWith(color: XColors.warn)),
        ],
        if (_error case final e?) ...[
          const SizedBox(height: 8),
          Text(e, style: XText.body.copyWith(color: XColors.danger)),
        ],
      ]),
    );
  }
}
