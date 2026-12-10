// SPDX-License-Identifier: AGPL-3.0-only
// The one bubble of a message's words, in every chat (class B of docs/CHECKLIST.md: T-7, T-12, T-20, T-21, T-22). A
// chat with a person, Support, an agent's chat, a group, Note to Self, a local agent's chat and the chat of a contact
// still being reached draw a text through it, so what a text can do is the same everywhere: an @name opens that person
// (mentions.dart), a very long one opens with "Read more", the words are selected on a computer and from the menu on a
// phone, and a right click is the message's menu (bubble_text.dart); "Forwarded" and the quote of the message it
// answers sit over the words, the time, "edited" and the delivery in its corner. Its fill is one of the two of every
// bubble (XBubble, D-UI-49). What differs between chats is a parameter, never a second bubble: a group's larger words,
// a meta line a chat draws under the bubble (a group's "who has it", D-191; a note's "saved"), a failed message's or my
// agent's tint. The other side's text is data: plain words, no markup and no links (SPEC §9).
// `test/widget/one_bubble_guard_test.dart` fails when a chat screen draws a message's words outside it.

import 'package:flutter/material.dart';

import '../../protocol/x_control.dart';
import '../../state/message_ops.dart' show MsgChat;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import 'bubble_text.dart';
import 'message_marks.dart';

/// The words of one message in its bubble.
class TextBubble extends StatelessWidget {
  const TextBubble({
    super.key,
    required this.id,
    required this.text,
    required this.mine,
    this.chat,
    this.reply,
    this.forwarded = false,
    this.meta,
    this.caption = false,
    this.large = false,
    this.fill,
    this.border,
    this.onFill,
    this.selectable,
    this.wordsKey,
  });

  /// The message's ID: the keys of its parts, and "Read more" kept open.
  final String id;
  final String text;

  /// The owner's own message: the brand blue on the right; the other side's fill otherwise.
  final bool mine;

  /// The chat [reply] quotes a message of.
  final MsgChat? chat;

  /// The message this one answers: its quote over the words (CONTROL §49, D-215).
  final ReplyView? reply;

  /// "Forwarded" over the words.
  final bool forwarded;

  /// The time, "edited" and the delivery in the bubble's bottom right corner ([MessageMeta], T-36); `null` where the
  /// chat draws them under the bubble.
  final Widget? meta;

  /// The caption of the photos right above it (T-29, T-43, album_caption.dart): its top corners meet them; the
  /// chat keeps the small gap above it.
  final bool caption;

  /// A group's larger words (the family groups, D-152).
  final bool large;

  /// Another fill than the side's: a message the daemon refused, my agent's tint (D-UI-18).
  final Color? fill;
  final BoxBorder? border;

  /// The words are on the brand blue: [mine] unless another [fill] is given.
  final bool? onFill;

  /// The words are selected with the pointer: on a computer. On a phone the long press is the message's menu, whose
  /// Select text selects them here.
  final bool? selectable;

  /// A key of the words themselves.
  final Key? wordsKey;

  /// The widest a bubble is.
  static const maxWidth = 560.0;

  @override
  Widget build(BuildContext context) {
    final blue = onFill ?? (mine && fill == null);
    const tail = Radius.circular(5);
    const round = Radius.circular(XRadius.bubble);
    // A caption's top corners meet the photos above it; the bottom corner on the bubble's side is its tail
    final top = caption ? tail : round;
    final words = BubbleText(
      text,
      key: wordsKey,
      id: id,
      selectable: selectable ?? !(AppScope.maybeOf(context)?.phone ?? false),
      style: large
          ? XText.body.copyWith(fontSize: XType.h3, height: 1.4, color: XBubble.text(mine: blue))
          : XText.body.copyWith(color: XBubble.text(mine: blue)),
      linkStyle: XText.label.copyWith(color: XBubble.link(mine: blue)),
    );
    final r = reply;
    final q = chat;
    return Container(
      constraints: const BoxConstraints(maxWidth: maxWidth),
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
      decoration: BoxDecoration(
        color: fill ?? XBubble.fill(mine: mine),
        borderRadius: BorderRadius.only(
            topLeft: top, topRight: top, bottomLeft: mine ? round : tail, bottomRight: mine ? tail : round),
        border: border,
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
        // Forwarded, and the message it answers: over the words, as Signal shows them
        if (forwarded || (r != null && q != null))
          Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              if (forwarded) ForwardedMark(messageId: id, onFill: blue),
              if (r != null && q != null) QuoteInBubble(chat: q, reply: r, messageId: id, onFill: blue),
            ]),
          ),
        Align(alignment: Alignment.centerLeft, widthFactor: 1, child: words),
        if (meta case final meta?) ...[const SizedBox(height: 4), meta],
      ]),
    );
  }
}
