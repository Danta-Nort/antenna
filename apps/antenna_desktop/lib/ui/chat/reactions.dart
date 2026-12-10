// SPDX-License-Identifier: AGPL-3.0-only
// Reactions under messages and photos (CONTROL §47, PROTOCOL §32, D-195), as in iMessage, Signal, Telegram and
// WhatsApp: the bar 👍 ❤️ 😂 😮 😢 👎 and "more" sits above the lifted message in its one long-press menu
// (message_menu.dart, T-30, T-41); a double tap puts ❤️; the reactions sit under the bubble as small pills with a count
// when several people chose the same emoji; a tap on one's own pill takes it back, a tap on the contact's pill answers
// with the same emoji. On a computer the bar is in the same menu at the pointer (a right click).
// The emoji are the contact's data (one emoji each, checked by the daemon): plain text.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/reactions.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import 'message_menu.dart' show MessageMenuScope;

/// The emoji the "more" picker offers after the bar's six (a small set of the most used, no keyboard needed).
const moreReactions = [
  '🔥', '🎉', '👏', '🙏', '💯', '🤔', '😍', '🥰', '😊', '😁', '🤣', '😅', //
  '😎', '🤯', '😱', '😡', '🥲', '😭', '🙈', '🤝', '💪', '👀', '✅', '❌', //
  '⭐', '💔', '🤗', '😴', '🤷', '🫶', '👌', '✌️', '🙌', '🚀', '☕', '🍾', //
];

/// One more thing the long-press menu offers under the bar.
class ReactionMenuAction {
  const ReactionMenuAction({required this.key, required this.icon, required this.label, required this.onSelected});
  final Key key;
  final IconData icon;
  final String label;

  /// Runs after the menu closed.
  final VoidCallback onSelected;
}

/// Ask the daemon for the owner's reaction [emoji] under [messageId] (the same one again takes it back); a refusal is
/// said in a snackbar.
Future<void> reactOrSay(BuildContext context, String linkId, String messageId, String? emoji) async {
  final m = AppScope.read(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final l = context.l;
  final name = m.contactById(linkId)?.label ?? '';
  try {
    await m.react(linkId, messageId, emoji);
  } on XControlException catch (e) {
    messenger?.showSnackBar(SnackBar(
      content: Text(e.code == XErrorCode.forbidden || e.code == XErrorCode.unknownCommand
          ? l.reactionNeedsUpdate(name)
          : l.reactionFailed),
    ));
  } on Exception {
    messenger?.showSnackBar(SnackBar(content: Text(l.reactionFailed)));
  }
}

/// The bar: the six reactions and "more". [current], the owner's own, is marked.
class ReactionBar extends StatelessWidget {
  const ReactionBar({super.key, required this.onPick, required this.onMore, this.current});
  final String? current;
  final ValueChanged<String> onPick;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Material(
      key: const Key('reaction-bar'),
      color: XColors.bg1,
      elevation: 6,
      shadowColor: XColors.shadow,
      shape: const StadiumBorder(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: XSpace.xs, vertical: XSpace.xs),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          for (final e in quickReactions)
            _EmojiButton(
              key: Key('reaction-bar-$e'),
              emoji: e,
              selected: e == current,
              label: e == current ? l.reactionRemoveLabel(e) : l.reactionAddLabel(e),
              onTap: () => onPick(e),
            ),
          IconButton(
            key: const Key('reaction-more'),
            tooltip: l.reactionMore,
            onPressed: onMore,
            icon: Icon(Icons.add_reaction_outlined, size: 22, color: XColors.textDim),
          ),
        ]),
      ),
    );
  }
}

class _EmojiButton extends StatelessWidget {
  const _EmojiButton(
      {super.key, required this.emoji, required this.selected, required this.label, required this.onTap});
  final String emoji;
  final bool selected;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        label: label,
        excludeSemantics: true,
        child: InkResponse(
          onTap: onTap,
          radius: 22,
          child: Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: selected ? BoxDecoration(color: XColors.accentSoft, shape: BoxShape.circle) : null,
            child: Text(emoji, style: const TextStyle(fontSize: XType.h2, height: 1.1)),
          ),
        ),
      );
}

/// "More": a small sheet of emoji; the chosen one, or `null` when closed.
Future<String?> showMoreReactions(BuildContext context, {required String title}) => showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      backgroundColor: XColors.bg1,
      builder: (context) => SafeArea(
        child: Padding(
          key: const Key('reaction-more-sheet'),
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: XText.label.copyWith(color: XColors.textDim)),
            const SizedBox(height: 8),
            Wrap(spacing: 4, runSpacing: 4, children: [
              for (final e in [...quickReactions, ...moreReactions])
                _EmojiButton(
                  key: Key('reaction-pick-$e'),
                  emoji: e,
                  selected: false,
                  label: context.l.reactionAddLabel(e),
                  onTap: () => Navigator.of(context).pop(e),
                ),
            ]),
          ]),
        ),
      ),
    );

/// The pills under a message: each emoji once, with a count when several people chose it; the owner's own is tinted
/// and a tap takes it back; a tap on the contact's answers with the same emoji.
class ReactionPills extends StatelessWidget {
  const ReactionPills({super.key, required this.linkId, required this.e});
  final String linkId;
  final ChatEntry e;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final pills = reactionPills(e.reactions);
    if (pills.isEmpty) return const SizedBox.shrink();
    return Padding(
      key: Key('reactions-${e.id}'),
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(spacing: 4, runSpacing: 4, children: [
        for (final p in pills)
          Semantics(
            button: true,
            label: p.mine ? l.reactionPillMine(p.emoji) : l.reactionPill(p.emoji, p.count),
            excludeSemantics: true,
            child: InkWell(
              key: Key('reaction-pill-${e.id}-${p.emoji}'),
              borderRadius: BorderRadius.circular(XRadius.xl),
              onTap: () => unawaited(reactOrSay(context, linkId, e.id, p.mine ? null : p.emoji)),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: p.mine ? XColors.accentSoft : XColors.bg2,
                  borderRadius: BorderRadius.circular(XRadius.xl),
                  border: Border.all(color: p.mine ? XColors.accentLine : XColors.line),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(p.emoji, style: const TextStyle(fontSize: XType.h3, height: 1.2)),
                  if (p.count > 1) ...[
                    const SizedBox(width: 4),
                    Text('${p.count}',
                        key: Key('reaction-count-${e.id}-${p.emoji}'),
                        style: XText.meta.copyWith(color: p.mine ? XColors.accent : XColors.textDim)),
                  ],
                ]),
              ),
            ),
          ),
      ]),
    );
  }
}

/// A message bubble that takes reactions on a touch screen: a long press opens the message's menu (message_menu.dart:
/// the reaction bar over Reply, Copy, Forward…), a double tap puts ❤️. On a computer the bubble keeps its text
/// selection, and its right-click menu has the same actions.
class Reactable extends StatelessWidget {
  const Reactable({super.key, required this.linkId, required this.e, required this.touch, required this.child});
  final String linkId;
  final ChatEntry e;

  /// A phone: the gestures are the bubble's (its text is copied from the menu, not selected).
  final bool touch;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!touch) return child;
    return GestureDetector(
      key: Key('reactable-${e.id}'),
      behavior: HitTestBehavior.opaque,
      // The row's one menu (message_menu.dart); a bubble is always inside a chat's row (T-41: no menu of its own)
      onLongPressStart: (d) {
        final scope = MessageMenuScope.maybeOf(context);
        assert(scope != null, 'a reactable bubble outside a message row');
        unawaited(scope?.open(context, d.globalPosition));
      },
      onDoubleTap: () => unawaited(reactOrSay(context, linkId, e.id, doubleTapReaction)),
      child: child,
    );
  }
}
