// SPDX-License-Identifier: AGPL-3.0-only
// One message row of a chat or a group (T-30): its menu's scope (the long press, a right click and a picture's or a
// file's menu inside it open the same menu), the swipe to the right that answers it on a phone, and in selection mode
// a circle beside it that a tap anywhere on the row turns on or off. The bars of selection mode are here too: the
// count and Cancel on top, Forward, Copy and Delete below, as Signal shows them.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/message_actions.dart';
import '../../state/message_ops.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import 'message_menu.dart';
import 'swipe_reply.dart';

class MessageRow extends StatefulWidget {
  const MessageRow(
      {super.key, required this.target, required this.child, this.preview, this.targetOfFile, this.members = const []});
  final MessageTarget target;
  final Widget child;

  /// An album row's photos, each a message of its own, [target] first: the row is selected as one (T-41).
  final List<MessageTarget> members;

  /// The lifted message in the phone's menu; [child] when not given.
  final Widget? preview;

  /// An album's photo as its own message.
  final MessageTarget? Function(FileInfo f)? targetOfFile;

  @override
  State<MessageRow> createState() => _MessageRowState();
}

class _MessageRowState extends State<MessageRow> {
  /// The message's own box: where the phone's menu lifts it from.
  final _box = GlobalKey();

  Rect? _rect() {
    final b = _box.currentContext?.findRenderObject();
    if (b is! RenderBox || !b.hasSize || !b.attached) return null;
    return b.localToGlobal(Offset.zero) & b.size;
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final target = widget.target;
    final selecting = m.selectingIn(target.chat);
    Widget body = KeyedSubtree(key: _box, child: widget.child);
    if (!selecting && m.phone && swipeReplies(target.facts(m.now()))) {
      body = SwipeToReply(onReply: () => m.startReply(target), child: body);
    }
    if (!selecting) {
      // Every kind of message opens its menu here (T-30): a long press on a phone, a right click on a computer. A
      // bubble with its own gesture (a text's reactions, a picture's own menu) still wins the arena, being deeper; a
      // file card, a voice message or a video, which have none, used to answer a long press with nothing.
      final inner = body;
      body = Builder(
        builder: (inRow) => GestureDetector(
          key: Key('message-row-${target.id}'),
          onLongPressStart: m.phone ? (d) => unawaited(openMessageMenu(inRow, d.globalPosition)) : null,
          onSecondaryTapUp: m.phone ? null : (d) => unawaited(openMessageMenu(inRow, d.globalPosition)),
          child: inner,
        ),
      );
    }
    body = MessageMenuScope(
        target: target,
        preview: widget.preview ?? widget.child,
        targetOfFile: widget.targetOfFile,
        members: widget.members,
        rect: _rect,
        child: body);
    if (!selecting) return body;
    final on = m.isSelected(target.id) || widget.members.any((x) => m.isSelected(x.id));
    return Semantics(
      key: Key('select-row-${target.id}'),
      selected: on,
      button: true,
      label: context.l.msgSelectCircle,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          HapticFeedback.selectionClick();
          m.toggleSelected(target, together: [for (final x in widget.members) if (x.id != target.id) x]);
        },
        child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          SizedBox(
            width: 44,
            height: 44,
            child: Center(
              child: AnimatedContainer(
                key: Key('select-circle-${target.id}'),
                duration: XMotion.fast,
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: on ? XColors.accentFill : Colors.transparent,
                  border: Border.all(color: on ? XColors.accentFill : XColors.lineStrong, width: 1.5),
                ),
                child: on ? Icon(Icons.check_rounded, size: 16, color: XColors.onAccent) : null,
              ),
            ),
          ),
          // The row's own taps (a photo's viewer, a voice message's play) wait while selecting
          Expanded(child: AbsorbPointer(child: body)),
        ]),
      ),
    );
  }
}

/// The top of a chat in selection mode: how many are selected, and Cancel.
class SelectionHeader extends StatelessWidget {
  const SelectionHeader({super.key, required this.chat});
  final MsgChat chat;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (!m.selectingIn(chat)) return const SizedBox.shrink();
    final l = context.l;
    return Container(
      key: const Key('selection-header'),
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: XSpace.s),
      decoration: BoxDecoration(color: XColors.bg1, border: Border(bottom: BorderSide(color: XColors.line))),
      child: Row(children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(left: XSpace.s),
            child: Text(l.msgSelectedCount(m.selectedMessages.length),
                key: const Key('selection-count'), style: XText.title),
          ),
        ),
        TextButton(
          key: const Key('selection-cancel'),
          style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
          onPressed: m.clearSelection,
          child: Text(l.commonCancel, style: XText.body.copyWith(fontSize: XType.h3, color: XColors.accent)),
        ),
      ]),
    );
  }
}

/// The bottom of a chat in selection mode: Forward, Copy, Delete, each when every selected message allows it.
class SelectionBottomBar extends StatelessWidget {
  const SelectionBottomBar({super.key, required this.chat});
  final MsgChat chat;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (!m.selectingIn(chat)) return const SizedBox.shrink();
    final l = context.l;
    final picked = m.selectedMessages;
    final can = selectionActions([for (final t in picked) t.facts(m.now())]);
    Widget button(Key key, IconData icon, String label, VoidCallback? onTap, {bool danger = false}) => Expanded(
          child: InkWell(
            key: key,
            onTap: onTap,
            child: SizedBox(
              height: 56,
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(icon,
                    size: 24,
                    color: onTap == null ? XColors.textMute : (danger ? XColors.danger : XColors.accent)),
                const SizedBox(height: 2),
                Text(label,
                    style: XText.meta.copyWith(
                        color: onTap == null ? XColors.textMute : (danger ? XColors.danger : XColors.text))),
              ]),
            ),
          ),
        );
    return SafeArea(
      top: false,
      child: Container(
        key: const Key('selection-bar'),
        decoration: BoxDecoration(color: XColors.bg1, border: Border(top: BorderSide(color: XColors.line))),
        child: Row(children: [
          button(const Key('selection-forward'), Icons.forward_rounded, l.msgActionForward,
              can.forward ? () => unawaited(forwardFlow(context, picked)) : null),
          button(const Key('selection-copy'), Icons.copy_rounded, l.msgActionCopy, can.copy ? () => _copy(context, picked) : null),
          button(const Key('selection-delete'), Icons.delete_outline_rounded, l.msgActionDelete,
              can.delete ? () => unawaited(deleteFlow(context, picked)) : null,
              danger: true),
        ]),
      ),
    );
  }

  /// The selected texts, oldest first, one per paragraph.
  Future<void> _copy(BuildContext context, List<MessageTarget> picked) async {
    final m = AppScope.read(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final copied = context.l.bubbleCopied;
    final ordered = [...picked]..sort((a, b) => a.sentAt.compareTo(b.sentAt));
    await Clipboard.setData(ClipboardData(text: ordered.map((t) => t.text).join('\n\n')));
    m.clearSelection();
    messenger?.showSnackBar(SnackBar(content: Text(copied), duration: const Duration(seconds: 2)));
  }
}
