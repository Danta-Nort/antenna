// SPDX-License-Identifier: AGPL-3.0-only
// Reactions (x-control/9, CONTROL §47, PROTOCOL §32, D-195): what is under a message, the `reactions` reply and event.
// A part of models.dart. The daemon checks every emoji (one emoji) and keeps one reaction per person per message.

part of 'models.dart';

/// One person's reaction under a message.
final class ReactionView {
  const ReactionView({required this.emoji, this.mine = false});

  factory ReactionView.fromJson(Json j) => ReactionView(emoji: _str(j, 'emoji'), mine: _bool(j, 'mine'));

  /// One emoji: the contact's word, checked by the daemon; plain text.
  final String emoji;

  /// The owner's own; otherwise the contact's person's.
  final bool mine;

  @override
  bool operator ==(Object other) => other is ReactionView && other.emoji == emoji && other.mine == mine;

  @override
  int get hashCode => Object.hash(emoji, mine);

  @override
  String toString() => 'ReactionView($emoji${mine ? ', mine' : ''})';
}

List<ReactionView> _reactions(Json j) => [for (final r in _list(j, 'reactions')) ReactionView.fromJson(r)];

/// The reactions of one message: the `react` reply and the `reactions` event.
final class ReactionsInfo {
  const ReactionsInfo({required this.contact, required this.linkId, required this.id, required this.reactions});

  factory ReactionsInfo.fromJson(Json j) => ReactionsInfo(
        contact: _optStr(j, 'contact') ?? '',
        linkId: _optStr(j, 'link_id') ?? '',
        id: _str(j, 'id'),
        reactions: _reactions(j),
      );

  final String contact;
  final String linkId;

  /// The message reacted to.
  final String id;

  /// What is under it now; empty when nothing.
  final List<ReactionView> reactions;
}

/// The reply to `react`.
final class ReactionsReply extends Reply {
  const ReactionsReply(this.info);
  final ReactionsInfo info;
}

/// A message's reactions changed, the owner's or the contact's (owner subscriptions only).
final class ReactionsEvent extends XEvent {
  const ReactionsEvent(this.info);
  final ReactionsInfo info;
}
