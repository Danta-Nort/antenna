// SPDX-License-Identifier: AGPL-3.0-only
// A phone chat row's actions, as Signal's (the owner, 2026-12-01), one implementation for both ways in: the swipes
// (right: Unread/Read, Pin/Unpin; left: Mute/Unmute, Delete, Archive) and the long-press menu. Read and mute are the
// core's (`mark_read`, `chat_set {notify}`; a group has no mute in the core, so its rows offer none); pin, archive and
// "marked unread" are the phone's own (chat_rows.dart). Delete removes a contact through its usual confirmation with
// the PIN, and leaves a group after an action sheet.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/chat_rows.dart';
import '../../state/threads.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../contact/contact_panel.dart' show confirmRevokeContact;
import '../widgets/sheet_close.dart';
import '../widgets/swipe_actions.dart';

/// The chat a row stands for: a person's chat or a group.
class ChatRowTarget {
  const ChatRowTarget.person(ContactInfo this.contact) : group = null;
  const ChatRowTarget.group(GroupInfo this.group) : contact = null;
  final ContactInfo? contact;
  final GroupInfo? group;

  String get row => contact != null ? personRowId(contact!.linkId) : groupRowId(group!.groupId);

  bool unread(AppModel m) => m.isRowMarkedUnread(row) || count(m) > 0;

  /// The row's count, as the row shows it: a person's chat alone when the contact has agent chats too.
  int count(AppModel m) {
    final c = contact;
    if (c == null) return m.groupUnread(group!.groupId);
    return m.agentChatsOf(c.linkId).isEmpty ? m.unreadOf(c) : m.chatUnread(c.linkId, ThreadKey.person);
  }

  bool muted(AppModel m) => contact != null && m.chatNotify(contact!.linkId, ThreadKey.person) == ChatNotify.off;

  /// Mute exists for a person's chat only (the core has none for groups).
  bool get canMute => contact != null;
}

/// What a row's action does; the swipes and the menu call these.
abstract final class ChatRowActions {
  static Future<void> toggleRead(BuildContext context, ChatRowTarget t) async {
    final m = AppScope.read(context);
    if (t.unread(m)) {
      m.setRowMarkedUnread(t.row, false);
      if (t.contact case final c?) {
        if (t.count(m) > 0) await m.markChatRead(c.linkId, ThreadKey.person);
      } else {
        m.markGroupRead(t.group!.groupId);
      }
    } else {
      m.setRowMarkedUnread(t.row, true);
    }
  }

  static void togglePin(BuildContext context, ChatRowTarget t) {
    final m = AppScope.read(context);
    m.setRowPinned(t.row, !m.isRowPinned(t.row));
  }

  static Future<void> toggleMute(BuildContext context, ChatRowTarget t) async {
    final c = t.contact;
    if (c == null) return;
    final m = AppScope.read(context);
    await m.setChatNotify(c.linkId, ThreadKey.person, t.muted(m) ? ChatNotify.byDefault : ChatNotify.off);
  }

  static void toggleArchive(BuildContext context, ChatRowTarget t) {
    final m = AppScope.read(context);
    m.setRowArchived(t.row, !m.isRowArchived(t.row));
  }

  /// A contact: its deletion with the usual confirmation (and the PIN). A group: after an action sheet, it is left (when
  /// still a member) and leaves the list (the core keeps a group one has left; the phone hides it).
  static Future<void> delete(BuildContext context, ChatRowTarget t) async {
    final m = AppScope.read(context);
    if (t.contact case final c?) {
      if (await confirmRevokeContact(context, c)) m.forgetRow(t.row);
      return;
    }
    final g = t.group!;
    final l = context.l;
    if (!await _sheet(context, g.isMember ? l.groupLeaveConfirm(g.name) : null, l.chatActionDelete)) return;
    if (!context.mounted) return;
    if (g.isMember && !await _leaveNow(context, g)) return;
    m.hideRow(t.row);
  }

  /// A group: leave it after an action sheet; it stays in the list with its messages.
  static Future<void> leave(BuildContext context, ChatRowTarget t) async {
    final g = t.group;
    if (g == null) return;
    final l = context.l;
    if (!await _sheet(context, l.groupLeaveConfirm(g.name), l.groupLeave)) return;
    if (context.mounted) await _leaveNow(context, g);
  }

  static Future<bool> _leaveNow(BuildContext context, GroupInfo g) async {
    final m = AppScope.read(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final failed = context.l.groupActionFailed;
    try {
      await m.leaveGroup(g.groupId);
      return true;
    } on XClientException catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text(failed('${e.runtimeType}'))));
      return false;
    }
  }

  /// An iOS action sheet: an optional line, the red action, Cancel.
  static Future<bool> _sheet(BuildContext context, String? question, String action) async =>
      await showModalBottomSheet<bool>(
        context: context,
        backgroundColor: XColors.bg1,
        builder: (sheet) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (question != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
                child: Text(question, style: XText.bodyDim, textAlign: TextAlign.center),
              ),
            ListTile(
              key: const Key('row-sheet-confirm'),
              title: Text(action, textAlign: TextAlign.center, style: XText.title.copyWith(color: XColors.danger)),
              onTap: () => Navigator.pop(sheet, true),
            ),
            const SheetCancelTile(),
          ]),
        ),
      ) ??
      false;

  /// Right swipe: Unread/Read (blue), Pin/Unpin (orange).
  static List<SwipeAction> start(BuildContext context, ChatRowTarget t) {
    final m = AppScope.of(context);
    final l = context.l;
    final unread = t.unread(m);
    final pinned = m.isRowPinned(t.row);
    return [
      SwipeAction(
        key: Key('row-action-${unread ? 'read' : 'unread'}'),
        label: unread ? l.chatActionRead : l.listFilterUnread,
        icon: unread ? Icons.mark_chat_read_outlined : Icons.mark_chat_unread_outlined,
        color: XColors.accentFill,
        onTap: () => unawaited(toggleRead(context, t)),
      ),
      SwipeAction(
        key: Key('row-action-${pinned ? 'unpin' : 'pin'}'),
        label: pinned ? l.chatMenuUnpin : l.chatMenuPin,
        icon: pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
        color: XColors.swipePin,
        onTap: () => togglePin(context, t),
      ),
    ];
  }

  /// Left swipe: Mute/Unmute (purple, a person's chat), Delete (red), Archive (grey).
  static List<SwipeAction> end(BuildContext context, ChatRowTarget t) {
    final m = AppScope.of(context);
    final l = context.l;
    final archived = m.isRowArchived(t.row);
    final muted = t.muted(m);
    return [
      if (t.canMute)
        SwipeAction(
          key: Key('row-action-${muted ? 'unmute' : 'mute'}'),
          label: muted ? l.chatActionUnmute : l.chatActionMute,
          icon: muted ? Icons.notifications_active_outlined : Icons.notifications_off_outlined,
          color: XColors.swipeMute,
          onTap: () => unawaited(toggleMute(context, t)),
        ),
      SwipeAction(
        key: const Key('row-action-delete'),
        label: l.chatActionDelete,
        icon: Icons.delete_outline_rounded,
        color: XColors.swipeDelete,
        onTap: () => unawaited(delete(context, t)),
      ),
      SwipeAction(
        key: Key('row-action-${archived ? 'unarchive' : 'archive'}'),
        label: archived ? l.chatMenuUnarchive : l.chatMenuArchive,
        icon: archived ? Icons.unarchive_outlined : Icons.archive_outlined,
        color: XColors.swipeArchive,
        onTap: () => toggleArchive(context, t),
      ),
    ];
  }
}

/// A phone row with its swipe actions.
class ChatRowSwipe extends StatelessWidget {
  const ChatRowSwipe(this.target, {super.key, required this.child});
  final ChatRowTarget target;
  final Widget child;

  @override
  Widget build(BuildContext context) => SwipeActions(
        key: ValueKey('swipe-${target.row}'),
        start: ChatRowActions.start(context, target),
        end: ChatRowActions.end(context, target),
        child: child,
      );
}

/// A row's marks on the phone: the pin, and a dot for a chat marked unread without a count.
class ChatRowMarks extends StatelessWidget {
  const ChatRowMarks(this.target, {super.key});
  final ChatRowTarget target;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final pinned = m.isRowPinned(target.row);
    final dot = m.isRowMarkedUnread(target.row);
    if (!pinned && !dot) return const SizedBox.shrink();
    return Row(mainAxisSize: MainAxisSize.min, children: [
      if (pinned) Icon(Icons.push_pin_rounded, key: const Key('row-pinned'), size: 14, color: XColors.textMute),
      if (dot) ...[
        const SizedBox(width: 4),
        Container(
          key: const Key('row-marked-unread'),
          width: 12,
          height: 12,
          decoration: BoxDecoration(color: XColors.accentFill, shape: BoxShape.circle),
        ),
      ],
    ]);
  }
}
