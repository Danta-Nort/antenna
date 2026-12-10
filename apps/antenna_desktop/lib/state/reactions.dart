// SPDX-License-Identifier: AGPL-3.0-only
// Reactions under messages (x-control/9, CONTROL §47, PROTOCOL §32, D-195): one emoji per person per message, like
// Signal, iMessage, Telegram and WhatsApp. The daemon keeps them and sends ours to the contact; this state shows what
// it says, puts the owner's choice on screen at once and takes it back when the daemon refuses. Reactions never count
// as unread and never notify. No text lives here: the screen words a refusal.

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'app_model.dart' show ChatThread;

/// The reactions offered first, in the bar's order (PROTOCOL §32 `QUICK`).
const quickReactions = ['👍', '❤️', '😂', '😮', '😢', '👎'];

/// What a double tap puts under a message.
const doubleTapReaction = '❤️';

/// One pill under a bubble: an emoji, how many people chose it, whether the owner is one of them.
typedef ReactionPill = ({String emoji, int count, bool mine});

/// [reactions] as pills, in the order each emoji first appears.
List<ReactionPill> reactionPills(List<ReactionView> reactions) {
  final order = <String>[];
  final count = <String, int>{};
  final mine = <String>{};
  for (final r in reactions) {
    if (!count.containsKey(r.emoji)) order.add(r.emoji);
    count[r.emoji] = (count[r.emoji] ?? 0) + 1;
    if (r.mine) mine.add(r.emoji);
  }
  return [for (final e in order) (emoji: e, count: count[e]!, mine: mine.contains(e))];
}

/// [reactions] with the owner's own replaced by [emoji] (`null`: taken back).
List<ReactionView> withMine(List<ReactionView> reactions, String? emoji) => [
      for (final r in reactions)
        if (!r.mine) r,
      if (emoji != null) ReactionView(emoji: emoji, mine: true),
    ];

/// The owner's own reaction among [reactions].
String? mineOf(List<ReactionView> reactions) => reactions.where((r) => r.mine).firstOrNull?.emoji;

mixin ReactionsMixin on ChangeNotifier {
  XDaemon get daemon;

  /// Notify the window (no error after dispose).
  void safeNotify();

  Map<String, ChatThread> get chats;

  /// The owner's reaction [emoji] under message [messageId] of [linkId], or none (`null`). Choosing the reaction that
  /// is already there takes it back, as in every messenger. The bubble changes at once; a refusal puts the previous
  /// reactions back and is rethrown for the screen to word.
  Future<void> react(String linkId, String messageId, String? emoji) async {
    final e = chats[linkId]?.byId(messageId);
    final before = e?.reactions ?? const <ReactionView>[];
    final next = emoji != null && mineOf(before) == emoji ? null : emoji;
    if (e != null) {
      e.reactions = withMine(before, next);
      safeNotify();
    }
    try {
      onReactions(await daemon.react(linkId, messageId, next));
    } catch (_) {
      if (e != null) {
        e.reactions = before;
        safeNotify();
      }
      rethrow;
    }
  }

  /// What the daemon says is under a message now (the `react` reply and the `reactions` event).
  void onReactions(ReactionsInfo info) {
    final e = chats[info.linkId]?.byId(info.id);
    if (e == null) return;
    e.reactions = info.reactions;
    safeNotify();
  }
}
