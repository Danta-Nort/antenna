// SPDX-License-Identifier: AGPL-3.0-only
// A long press on a phone chat row, as iOS's context menus in Signal and Messages (the owner, 2026-12-01): the screen
// blurs, the row lifts into a preview of the conversation (its latest messages, scrollable), and a menu below it has
// the row's actions (chat_row_actions.dart, the same ones the swipes have). A tap on the preview opens the chat; a tap
// beside it closes the menu. Built in Flutter (a route over the list), no platform view: Flutter's
// CupertinoContextMenu takes the row's own taps and swipes for its gesture, so the row would stop opening the chat.
//
// The preview only reads what the app already holds: it never marks anything read and sends no read receipt (the
// owner: only an opened chat counts), so a chat's count stays after a peek.

import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart' show FolderChatKind;
import '../../state/folders.dart';
import '../../state/format.dart';
import '../../state/threads.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../groups/group_rows.dart' show GroupAvatar;
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';
import 'chat_row_actions.dart';
import 'folder_sheets.dart' show showAddToFolder;

/// Opens the peek of [t]; [open] opens the chat (the row's own tap).
Future<void> showChatPeek(BuildContext context, ChatRowTarget t, {required VoidCallback open}) {
  unawaited(HapticFeedback.mediumImpact());
  final rowContext = context;
  return Navigator.of(context).push<void>(PageRouteBuilder<void>(
    opaque: false,
    barrierDismissible: true,
    transitionDuration: XMotion.normal,
    reverseTransitionDuration: XMotion.fast,
    pageBuilder: (context, animation, _) => _Peek(t, rowContext: rowContext, open: open),
    transitionsBuilder: (context, animation, _, child) => FadeTransition(
      opacity: animation,
      child: ScaleTransition(
        scale: Tween(begin: 0.94, end: 1.0).animate(CurvedAnimation(parent: animation, curve: Curves.easeOutBack)),
        child: child,
      ),
    ),
  ));
}

class _Peek extends StatelessWidget {
  const _Peek(this.t, {required this.rowContext, required this.open});
  final ChatRowTarget t;

  /// The list's context: the actions run there, after this route has closed.
  final BuildContext rowContext;
  final VoidCallback open;

  void _then(BuildContext context, void Function() action) {
    Navigator.of(context).pop();
    action();
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final unread = t.unread(m);
    final pinned = m.isRowPinned(t.row);
    final archived = m.isRowArchived(t.row);
    final muted = t.muted(m);
    final g = t.group;
    final item = _MenuItem.new;
    final size = MediaQuery.sizeOf(context);
    return Stack(children: [
      Positioned.fill(
        child: GestureDetector(
          key: const Key('peek-backdrop'),
          onTap: () => Navigator.of(context).pop(),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: ColoredBox(color: XColors.scrim.withValues(alpha: 0.25)),
          ),
        ),
      ),
      SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              GestureDetector(
                key: const Key('peek-preview'),
                onTap: () => _then(context, open),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(XRadius.xl),
                  child: Container(
                    height: (size.height * 0.42).clamp(220, 380),
                    color: XColors.bg1,
                    child: _Preview(t),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 280),
                  child: Material(
                    key: const Key('peek-menu'),
                    color: XColors.bg1,
                    borderRadius: BorderRadius.circular(XRadius.l),
                    clipBehavior: Clip.antiAlias,
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      item('peek-${unread ? 'read' : 'unread'}', unread ? l.chatActionRead : l.listFilterUnread,
                          unread ? Icons.mark_chat_read_outlined : Icons.mark_chat_unread_outlined,
                          () => _then(context, () => unawaited(ChatRowActions.toggleRead(rowContext, t)))),
                      if (t.canMute)
                        item('peek-${muted ? 'unmute' : 'mute'}', muted ? l.chatActionUnmute : l.chatActionMute,
                            muted ? Icons.notifications_active_outlined : Icons.notifications_off_outlined,
                            () => _then(context, () => unawaited(ChatRowActions.toggleMute(rowContext, t)))),
                      item('peek-${pinned ? 'unpin' : 'pin'}', pinned ? l.chatMenuUnpin : l.chatMenuPin,
                          pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
                          () => _then(context, () => ChatRowActions.togglePin(rowContext, t))),
                      item('peek-${archived ? 'unarchive' : 'archive'}',
                          archived ? l.chatMenuUnarchive : l.chatMenuArchive,
                          archived ? Icons.unarchive_outlined : Icons.archive_outlined,
                          () => _then(context, () => ChatRowActions.toggleArchive(rowContext, t))),
                      // Folders (D-230): into the owner's folders, and the owner's word on People or Agents
                      if (m.foldersSupported == true) ...[
                        item('peek-add-to-folder', l.chatAddToFolder, Icons.create_new_folder_outlined,
                            () => _then(context, () => unawaited(showAddToFolder(rowContext, t.row)))),
                        if (m.rowIsAgent(t.row))
                          item('peek-move-people', l.chatMoveToPeople, Icons.person_outline_rounded,
                              () => _then(context, () => unawaited(m.setChatKind(t.row, FolderChatKind.person))))
                        else
                          item('peek-move-agents', l.chatMoveToAgents, Icons.smart_toy_outlined,
                              () => _then(context, () => unawaited(m.setChatKind(t.row, FolderChatKind.agent)))),
                      ],
                      Divider(height: 8, thickness: 8, color: XColors.bg2),
                      if (g != null && g.isMember)
                        item('peek-leave', l.groupLeave, Icons.logout_rounded,
                            () => _then(context, () => unawaited(ChatRowActions.leave(rowContext, t))),
                            danger: true),
                      item('peek-delete', l.chatActionDelete, Icons.delete_outline_rounded,
                          () => _then(context, () => unawaited(ChatRowActions.delete(rowContext, t))),
                          danger: true),
                    ]),
                  ),
                ),
              ),
            ]),
          ),
        ),
      ),
    ]);
  }
}

class _MenuItem extends StatelessWidget {
  const _MenuItem(this.id, this.label, this.icon, this.onTap, {this.danger = false});
  final String id;
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final color = danger ? XColors.danger : XColors.text;
    return InkWell(
      key: Key(id),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(children: [
          Expanded(child: Text(label, style: XText.body.copyWith(color: color))),
          Icon(icon, size: 20, color: color),
        ]),
      ),
    );
  }
}

/// The conversation's latest messages, read-only: what the app holds, nothing asked of the core.
class _Preview extends StatelessWidget {
  const _Preview(this.t);
  final ChatRowTarget t;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final now = m.now();
    final c = t.contact;
    final g = t.group;
    final lines = <(bool out, String text, DateTime at)>[
      if (c != null)
        for (final e in m.chatOf(c.linkId))
          if (threadOf(e) == ThreadKey.person && e.text.trim().isNotEmpty) (e.outgoing, e.text.trim(), e.at),
      if (g != null)
        for (final x in m.linesOf(g.groupId))
          if (x.kind == 'text' && (x.text ?? '').trim().isNotEmpty) (x.own, x.text!.trim(), x.at),
    ];
    final last = lines.length > 30 ? lines.sublist(lines.length - 30) : lines;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
        child: Row(children: [
          if (c != null)
            PersonAvatar(c, size: 32)
          else
            GroupAvatar(g!.name, picture: m.groupPicture(g.photo), size: 32),
          const SizedBox(width: 8),
          Expanded(
            child: Text(c != null ? contactName(l, c) : g!.name,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontWeight: FontWeight.w600)),
          ),
        ]),
      ),
      Divider(height: 1, color: XColors.line),
      Expanded(
        child: ListView(
          key: const Key('peek-messages'),
          reverse: true,
          padding: const EdgeInsets.all(12),
          children: [
            for (final (out, text, at) in last.reversed)
              Align(
                alignment: out ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  margin: const EdgeInsets.only(top: 4),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  constraints: const BoxConstraints(maxWidth: 260),
                  decoration: BoxDecoration(
                    color: XBubble.fill(mine: out),
                    borderRadius: BorderRadius.circular(XRadius.l),
                  ),
                  child: Text.rich(
                    TextSpan(children: [
                      TextSpan(text: text),
                      TextSpan(text: '  ${hhmm(at)}', style: XText.meta.copyWith(color: XBubble.meta(mine: out))),
                    ]),
                    style: XText.body.copyWith(color: XBubble.text(mine: out)),
                  ),
                ),
              ),
            if (last.isEmpty)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(dayInWords(l, now, now), style: XText.bodyDim, textAlign: TextAlign.center),
              ),
          ],
        ),
      ),
    ]);
  }
}
