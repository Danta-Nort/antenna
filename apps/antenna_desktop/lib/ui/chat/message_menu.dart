// SPDX-License-Identifier: AGPL-3.0-only
// A message's actions on screen (T-30, D-215), as Signal on the iPhone shows them: a long press lifts the message over
// the dimmed chat, the reaction bar above it and the menu under it (Reply, Copy, Forward, Select, Select text, Edit,
// Delete, Info); on a computer a right click opens the same menu where the pointer is. What the menu offers is the one
// table of state/message_actions.dart, for a text, a photo, an album's photo, a voice message, a video and a file, in
// a chat with a person, Support, an agent and a group alike. Every row of a chat sits in a [MessageMenuScope], so the
// widgets inside it (the text's own long press and right-click menu, a picture's long press, a file's menu) open the
// same menu for the same message. The actions themselves are message_ops.dart's.

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/format.dart';
import '../../state/message_actions.dart';
import '../../state/message_ops.dart';
import '../../state/reactions.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../groups/group_delivery.dart' show showGroupMessageInfo;
import '../groups/group_text.dart' show groupMemberName;
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';
import 'bubble_text.dart' show copyMessageText, selectMessageText;
import 'message_targets.dart';
import 'reactions.dart';

/// The message a chat row shows, for every menu inside the row.
class MessageMenuScope extends InheritedWidget {
  const MessageMenuScope(
      {super.key,
      required this.target,
      this.members = const [],
      this.preview,
      this.targetOfFile,
      this.rect,
      required super.child});

  /// Where the row's message is on screen now.
  final Rect? Function()? rect;

  /// The row's message (an album row: its first photo).
  final MessageTarget target;

  /// An album row's photos, each a message of its own (empty: the row is one message). Select takes them all.
  final List<MessageTarget> members;

  /// What the lifted message looks like over the dimmed chat (the phone); `null`: the menu alone.
  final Widget? preview;

  /// An album's photo is a message of its own: the photo's target.
  final MessageTarget? Function(FileInfo f)? targetOfFile;

  /// The scope of the row around [context], without depending on it.
  static MessageMenuScope? maybeOf(BuildContext context) => context.getInheritedWidgetOfExactType<MessageMenuScope>();

  /// The menu of this row's message, or of one photo of its album ([file], or the member [member] by ID), at [at],
  /// with [extra] actions (the file's own menu). Whichever photo was pressed, the whole row is lifted (T-41): an album
  /// is one bubble on screen, as in Telegram and iMessage, and the bar and the menu never cover it.
  Future<void> open(BuildContext context, Offset at,
      {FileInfo? file, String? member, List<ReactionMenuAction> extra = const []}) {
    final t = (file == null ? null : targetOfFile?.call(file)) ??
        (member == null ? null : members.where((x) => x.id == member).firstOrNull) ??
        target;
    return showMessageActions(context, t,
        at: at,
        from: rect?.call(),
        preview: preview,
        together: [for (final x in [target, ...members]) if (x.id != t.id) x],
        extra: extra);
  }

  @override
  bool updateShouldNotify(MessageMenuScope old) => old.target != target || old.preview != preview;
}

/// The words of action [a].
String msgActionLabel(AppLocalizations l, MsgAction a) => switch (a) {
      MsgAction.reply => l.msgActionReply,
      MsgAction.copy => l.msgActionCopy,
      MsgAction.forward => l.msgActionForward,
      MsgAction.select => l.msgActionSelect,
      MsgAction.selectText => l.msgActionSelectText,
      MsgAction.edit => l.msgActionEdit,
      MsgAction.deleteForMe || MsgAction.deleteForEveryone => l.msgActionDelete,
      MsgAction.info => l.msgActionInfo,
    };

IconData msgActionIcon(MsgAction a) => switch (a) {
      MsgAction.reply => Icons.reply_rounded,
      MsgAction.copy => Icons.copy_rounded,
      MsgAction.forward => Icons.forward_rounded,
      MsgAction.select => Icons.check_circle_outline_rounded,
      MsgAction.selectText => Icons.text_fields_rounded,
      MsgAction.edit => Icons.edit_outlined,
      MsgAction.deleteForMe || MsgAction.deleteForEveryone => Icons.delete_outline_rounded,
      MsgAction.info => Icons.info_outline_rounded,
    };

/// The rows of a menu for [t] now: the table's actions with the two deletes as one Delete (its dialog asks which).
List<MsgAction> menuActionsOf(AppModel m, MessageTarget t) => [
      for (final a in messageActions(t.facts(m.now())))
        if (a != MsgAction.deleteForEveryone) a,
    ];

/// The owner's own reaction to [t], for the bar.
String? _mineOf(AppModel m, MessageTarget t) =>
    t.chat.linkId == null ? null : mineOf(m.chats[t.chat.linkId]?.byId(t.id)?.reactions ?? const []);

final class _MoreReactions {
  const _MoreReactions();
}

/// The menu of [t]: on a phone over the dimmed chat with the message lifted at [from] ([preview]), on a computer at the
/// pointer [at]. [extra]: more rows after the actions (a file's own menu); [together]: what Select takes with [t] (the
/// rest of its album).
Future<void> showMessageActions(
  BuildContext context,
  MessageTarget t, {
  required Offset at,
  Rect? from,
  Widget? preview,
  List<MessageTarget> together = const [],
  List<ReactionMenuAction> extra = const [],
}) async {
  final m = AppScope.read(context);
  final l = context.l;
  final actions = menuActionsOf(m, t);
  final react = reactable(t.facts(m.now())) && t.chat.linkId != null;
  if (actions.isEmpty && extra.isEmpty && !react) return;
  final phone = m.phone;
  if (phone) unawaited(HapticFeedback.mediumImpact());
  final current = _mineOf(m, t);
  final lift = phone && from != null && preview != null;
  final picked = await showGeneralDialog<Object>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: XColors.scrim.withValues(alpha: phone ? 0.35 : 0.12),
    transitionDuration: const Duration(milliseconds: 160),
    transitionBuilder: (context, a, _, child) => FadeTransition(
      opacity: a,
      child: ScaleTransition(scale: Tween(begin: 0.96, end: 1.0).animate(a), child: child),
    ),
    pageBuilder: (dialogContext, _, _) {
      final size = MediaQuery.sizeOf(dialogContext);
      final pad = MediaQuery.paddingOf(dialogContext);
      const menuWidth = 250.0;
      const rowH = 48.0;
      const barH = 56.0;
      const gap = 8.0;
      final rows = actions.length + extra.length;
      // The rows and the hairlines between them
      final menuH = rows * rowH + math.max(0, rows - 1);
      final bar = react
          ? ReactionBar(
              current: current,
              onPick: (emoji) => Navigator.of(dialogContext).pop(emoji),
              onMore: () => Navigator.of(dialogContext).pop(const _MoreReactions()),
            )
          : null;
      final menu = _MenuList(
        actions: actions,
        extra: extra,
        onAction: (a) => Navigator.of(dialogContext).pop(a),
        onExtra: (a) => Navigator.of(dialogContext).pop(a),
      );
      final top0 = pad.top + 8;
      final bottom0 = size.height - pad.bottom - 8;
      if (!lift) {
        // The menu where the pointer is (a computer, or nothing to lift)
        final h = (react ? barH + gap : 0) + menuH;
        final left = (at.dx - (phone ? menuWidth / 2 : 0)).clamp(8.0, math.max(8.0, size.width - math.max(menuWidth, 330) - 8));
        final top = (at.dy - (react ? barH + gap : 0)).clamp(top0, math.max(top0, bottom0 - h));
        return Stack(children: [
          Positioned(
            left: left.toDouble(),
            top: top.toDouble(),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (bar != null) ...[bar, const SizedBox(height: gap)],
              SizedBox(width: menuWidth, child: menu),
            ]),
          ),
        ]);
      }
      // The lifted message where it was, the bar above it and the menu under it; moved up or down as a whole when it
      // does not fit (T-41). A message taller than the room left is made smaller to fit whole (a photo, an album), as
      // Telegram and iMessage do, down to [minScale]; a taller one (a long text) keeps its size and scrolls in its box.
      // Nothing of the bar or the menu ever lies over it.
      const minScale = 0.6;
      final room = math.max(48.0, bottom0 - top0 - (react ? barH + gap : 0) - gap - menuH);
      final fits = from.height <= room;
      final scale = fits ? 1.0 : math.max(minScale, room / from.height);
      final scrolls = !fits && from.height * scale > room;
      final previewW = scrolls ? from.width : from.width * scale;
      final previewH = math.min(from.height * scale, room);
      final total = (react ? barH + gap : 0) + previewH + gap + menuH;
      final want = from.top - (react ? barH + gap : 0);
      final top = want.clamp(top0, math.max(top0, bottom0 - total));
      final mineSide = t.mine;
      // The lifted message keeps its side: its own edge stays where it was in the chat
      final previewLeft = mineSide ? from.right - previewW : from.left;
      final menuLeft = mineSide
          ? (from.right - menuWidth).clamp(8.0, math.max(8.0, size.width - menuWidth - 8))
          : from.left.clamp(8.0, math.max(8.0, size.width - menuWidth - 8));
      // The row's own widgets (ink, text) as in the chat: a transparent sheet under them
      final shown = Material(type: MaterialType.transparency, child: preview);
      final Widget lifted = scrolls
          ? SingleChildScrollView(
              key: const Key('message-menu-lifted-scroll'),
              child: IgnorePointer(child: shown),
            )
          : IgnorePointer(
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: from.width,
                  maxWidth: from.width,
                  minHeight: 0,
                  maxHeight: double.infinity,
                  child: Transform.scale(scale: scale, alignment: Alignment.topLeft, child: shown),
                ),
              ),
            );
      return Stack(children: [
        Positioned.fill(
          child: IgnorePointer(
            child: BackdropFilter(filter: ui.ImageFilter.blur(sigmaX: 6, sigmaY: 6), child: const SizedBox.expand()),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: top.toDouble(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (bar != null)
                Align(
                  alignment: mineSide ? Alignment.centerRight : Alignment.centerLeft,
                  child: Padding(
                    padding: EdgeInsets.only(
                        left: mineSide ? 8 : math.max(8, from.left),
                        right: mineSide ? math.max(8, size.width - from.right) : 8),
                    child: bar,
                  ),
                ),
              if (bar != null) const SizedBox(height: gap),
              Padding(
                padding: EdgeInsets.only(left: math.max(0, previewLeft)),
                child: SizedBox(
                  key: const Key('message-menu-lifted'),
                  width: previewW,
                  height: previewH,
                  child: lifted,
                ),
              ),
              const SizedBox(height: gap),
              Padding(
                padding: EdgeInsets.only(left: menuLeft.toDouble()),
                child: Align(alignment: Alignment.centerLeft, child: SizedBox(width: menuWidth, child: menu)),
              ),
            ],
          ),
        ),
      ]);
    },
  );
  if (!context.mounted) return;
  switch (picked) {
    case final String emoji:
      await reactOrSay(context, t.chat.linkId!, t.id, emoji);
    case _MoreReactions():
      final emoji = await showMoreReactions(context, title: l.reactionMoreTitle);
      if (emoji != null && context.mounted) await reactOrSay(context, t.chat.linkId!, t.id, emoji);
    case final MsgAction a:
      await runMessageAction(context, t, a, together: together);
    case final ReactionMenuAction a:
      a.onSelected();
  }
}

/// The menu's rows, as an iPhone's context menu: the words on the left, the icon on the right, Delete in red.
class _MenuList extends StatelessWidget {
  const _MenuList({required this.actions, required this.extra, required this.onAction, required this.onExtra});
  final List<MsgAction> actions;
  final List<ReactionMenuAction> extra;
  final ValueChanged<MsgAction> onAction;
  final ValueChanged<ReactionMenuAction> onExtra;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    Widget row({required Key key, required String label, required IconData icon, required VoidCallback onTap, bool danger = false}) {
      final color = danger ? XColors.danger : XColors.text;
      return InkWell(
        key: key,
        onTap: onTap,
        child: SizedBox(
          height: 48,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: XSpace.l),
            child: Row(children: [
              Expanded(child: Text(label, style: XText.body.copyWith(fontSize: XType.h3, color: color))),
              Icon(icon, size: 20, color: danger ? XColors.danger : XColors.textDim),
            ]),
          ),
        ),
      );
    }

    final children = <Widget>[
      for (final a in actions)
        row(
          key: Key('message-menu-${a.name}'),
          label: msgActionLabel(l, a),
          icon: msgActionIcon(a),
          danger: a == MsgAction.deleteForMe,
          onTap: () => onAction(a),
        ),
      for (final a in extra) row(key: a.key, label: a.label, icon: a.icon, onTap: () => onExtra(a)),
    ];
    return Material(
      key: const Key('message-menu'),
      color: XColors.bg1,
      elevation: 3,
      shadowColor: XColors.shadow,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(XRadius.l), side: BorderSide(color: XColors.line, width: 0.5)),
      clipBehavior: Clip.antiAlias,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) Divider(height: 1, thickness: 0.5, color: XColors.line),
          children[i],
        ],
      ]),
    );
  }
}

/// Run action [a] on [t]; Select takes [together] with it (the rest of its album).
Future<void> runMessageAction(BuildContext context, MessageTarget t, MsgAction a,
    {List<MessageTarget> together = const []}) async {
  final m = AppScope.read(context);
  switch (a) {
    case MsgAction.reply:
      m.startReply(t);
    case MsgAction.copy:
      await copyMessageText(context, t.text);
    case MsgAction.forward:
      await forwardFlow(context, [t]);
    case MsgAction.select:
      m.startSelection(t, together: together);
    case MsgAction.selectText:
      // In the bubble itself, all of it selected (T-36), as Telegram's Select; a bubble off screen: Copy
      if (!selectMessageText(t.id)) await copyMessageText(context, t.text);
    case MsgAction.edit:
      m.startEdit(t);
    case MsgAction.deleteForMe || MsgAction.deleteForEveryone:
      await deleteFlow(context, [t]);
    case MsgAction.info:
      await showMessageInfo(context, t);
  }
}

/// Who wrote [t], as the chat names them.
String authorOf(BuildContext context, MessageTarget t) {
  final l = context.l;
  if (t.mine) return l.approvalsYou;
  if (t.chat.isGroup) return groupMemberName(l, you: false, contact: t.contact);
  final c = AppScope.read(context).contactById(t.chat.linkId!);
  return c == null ? '' : contactName(l, c);
}

/// The words for a refused action.
String messageOpFailureText(AppLocalizations l, MessageOpFailure r) => switch (r) {
      MessageOpFailure.needsUpdate => l.msgNeedsUpdate,
      MessageOpFailure.notAllowed => l.msgNotAllowed,
      MessageOpFailure.notFound => l.msgNotFound,
      MessageOpFailure.notReady => l.msgForwardNotReady,
      MessageOpFailure.held => l.msgForwardHeld,
      MessageOpFailure.secret => l.msgForwardSecret,
      MessageOpFailure.noFiles => l.msgForwardNoFiles,
      MessageOpFailure.failed => l.msgFailed,
    };

void _say(ScaffoldMessengerState? messenger, String text) =>
    messenger?.showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 3)));

/// Delete [targets]: the dialog asks for this device or for everyone (when every one may still go for everyone).
Future<void> deleteFlow(BuildContext context, List<MessageTarget> targets) async {
  if (targets.isEmpty) return;
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final can = selectionActions([for (final t in targets) t.facts(m.now())]);
  final everyone = await showModalBottomSheet<bool>(
    context: context,
    useRootNavigator: true,
    backgroundColor: XColors.bg1,
    builder: (sheet) => SafeArea(
      child: Padding(
        key: const Key('message-delete-sheet'),
        padding: const EdgeInsets.fromLTRB(XSpace.l, XSpace.l, XSpace.l, XSpace.s),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(targets.length == 1 ? l.msgDeleteOne : l.msgDeleteMany(targets.length),
              textAlign: TextAlign.center, style: XText.title),
          const SizedBox(height: XSpace.l),
          if (can.deleteForEveryone)
            _SheetButton(
                key: const Key('message-delete-everyone'),
                label: l.msgDeleteForEveryone,
                danger: true,
                onTap: () => Navigator.of(sheet).pop(true)),
          _SheetButton(
              key: const Key('message-delete-me'),
              label: l.msgDeleteForMe,
              danger: true,
              onTap: () => Navigator.of(sheet).pop(false)),
          _SheetButton(key: const Key('message-delete-cancel'), label: l.commonCancel, onTap: () => Navigator.of(sheet).pop()),
        ]),
      ),
    ),
  );
  if (everyone == null) return;
  if (m.selectionChat != null) m.clearSelection();
  try {
    await m.deleteMessages(targets, everyone: everyone);
  } on MessageOpException catch (e) {
    _say(messenger, messageOpFailureText(l, e.reason));
  }
}

class _SheetButton extends StatelessWidget {
  const _SheetButton({super.key, required this.label, required this.onTap, this.danger = false});
  final String label;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: XSpace.s),
        child: SizedBox(
          height: 50,
          child: TextButton(
            style: TextButton.styleFrom(
              backgroundColor: XColors.bg2,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(XRadius.l)),
            ),
            onPressed: onTap,
            child: Text(label,
                style: XText.body.copyWith(
                    fontSize: XType.h3, fontWeight: FontWeight.w600, color: danger ? XColors.danger : XColors.accent)),
          ),
        ),
      );
}

/// Forward [targets] to a chat the person picks; said in a snackbar.
Future<void> forwardFlow(BuildContext context, List<MessageTarget> targets) async {
  if (targets.isEmpty) return;
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final to = await chooseForwardTarget(context);
  if (to == null) return;
  if (m.selectionChat != null) m.clearSelection();
  try {
    for (final t in targets) {
      await m.forwardMessage(t, to.chat);
    }
    _say(messenger, l.msgForwardedTo(to.name));
  } on MessageOpException catch (e) {
    _say(messenger, messageOpFailureText(l, e.reason));
  }
}

/// A chat to forward to: the owner's contacts (not pending, not blocked) and the groups they are in.
typedef ForwardTarget = ({MsgChat chat, String name});

Future<ForwardTarget?> chooseForwardTarget(BuildContext context) {
  final m = AppScope.read(context);
  final l = context.l;
  final people = [
    for (final c in m.contacts)
      if (c.state != ContactState.pending && !c.blocked) c,
  ];
  final groups = [for (final g in m.listedGroups) if (g.isMember) g];
  return showModalBottomSheet<ForwardTarget>(
    context: context,
    useRootNavigator: true,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: XColors.bg1,
    builder: (sheet) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.7),
        child: Column(
            key: const Key('forward-picker'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(l.filesForwardTo, style: XText.title),
              ),
              Flexible(
                child: ListView(shrinkWrap: true, children: [
                  for (final c in people)
                    ListTile(
                      key: Key('forward-to-${c.linkId.substring(0, 8)}'),
                      minTileHeight: 52,
                      leading: PersonAvatar(c, size: 36),
                      title: Text(contactName(l, c), maxLines: 1, overflow: TextOverflow.ellipsis),
                      onTap: () => Navigator.of(sheet).pop((chat: MsgChat.link(c.linkId), name: contactName(l, c))),
                    ),
                  if (groups.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                      child: Text(l.msgForwardGroups, style: XText.label.copyWith(color: XColors.textDim)),
                    ),
                  for (final g in groups)
                    ListTile(
                      key: Key('forward-to-group-${g.groupId.substring(0, 8)}'),
                      minTileHeight: 52,
                      leading: const Icon(Icons.groups_outlined),
                      title: Text(g.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                      onTap: () => Navigator.of(sheet).pop((chat: MsgChat.group(g.groupId), name: g.name)),
                    ),
                ]),
              ),
            ]),
      ),
    ),
  );
}

/// When the owner's own message [t] went, reached the contact and was read; a group's has its own page (who has it).
Future<void> showMessageInfo(BuildContext context, MessageTarget t) async {
  final m = AppScope.read(context);
  final l = context.l;
  if (t.chat.groupId case final g?) {
    final x = m.linesOf(g).where((x) => x.id == t.id).firstOrNull;
    if (x != null) await showGroupMessageInfo(context, g, x);
    return;
  }
  final e = m.chats[t.chat.linkId]?.byId(t.id);
  final d = e?.delivery;
  final delivered = d == Delivery.delivered || d == Delivery.read;
  final read = e?.readMs;
  String at(DateTime x) => '${dayLabel(l, x, m.now())} ${hhmm(x)}';
  await showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    showDragHandle: true,
    backgroundColor: XColors.bg1,
    builder: (sheet) => SafeArea(
      child: Padding(
        key: const Key('message-info'),
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(l.msgInfoTitle, style: XText.title),
          const SizedBox(height: 12),
          _InfoRow(label: l.msgInfoSent, value: at(t.sentAt)),
          _InfoRow(label: l.msgInfoDelivered, value: delivered ? '✓' : l.msgInfoNotYet),
          _InfoRow(
              label: l.msgInfoRead,
              value: read != null
                  ? at(DateTime.fromMillisecondsSinceEpoch(read))
                  : (d == Delivery.read ? '✓' : l.msgInfoNotYet)),
        ]),
      ),
    ),
  );
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 44,
        child: Row(children: [
          Expanded(child: Text(label, style: XText.body.copyWith(fontSize: XType.h3))),
          Text(value, style: XText.body.copyWith(color: XColors.textDim)),
        ]),
      );
}

/// The menu of the message of the row around [context] (a long press, a right click) at [at], or of its album's photo
/// [file] or [member]; nothing outside a row.
Future<void> openMessageMenu(BuildContext context, Offset at,
    {FileInfo? file, String? member, List<ReactionMenuAction> extra = const []}) {
  final scope = MessageMenuScope.maybeOf(context);
  if (scope == null) return Future.value();
  return scope.open(context, at, file: file, member: member, extra: extra);
}

/// The target of [f] in the chat it is in, for a menu outside any row (Media and files).
MessageTarget? fileTarget(BuildContext context, FileInfo f) => targetOfFile(AppScope.read(context), f);
