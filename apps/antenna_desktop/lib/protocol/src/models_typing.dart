// SPDX-License-Identifier: AGPL-3.0-only
// "Typing" (x-control/9, CONTROL §52, PROTOCOL §35, D-231): the `typing` reply and event. A part of models.dart. The
// daemon decides who gets the owner's typing (its presence rule, the contact's `typing/1`, one frame per 5 s) and
// turns a contact's off by itself 15 s after its last frame and when its message arrives.

part of 'models.dart';

/// A contact's typing (the event), or what became of the owner's (the reply).
final class TypingInfo {
  const TypingInfo({required this.contact, required this.linkId, required this.on, this.outcome = ''});

  factory TypingInfo.fromJson(Json j) => TypingInfo(
        contact: _optStr(j, 'contact') ?? '',
        linkId: _optStr(j, 'link_id') ?? '',
        on: _bool(j, 'on'),
        outcome: _optStr(j, 'outcome') ?? '',
      );

  final String contact;
  final String linkId;
  final bool on;

  /// The reply only: `sent`, `later`, `unchanged` (it goes, or the contact already sees it); `presence`, `update`,
  /// `mailbox`, `not_accepted` (nothing goes to this contact).
  final String outcome;

  /// Nothing goes to this contact now, whatever the window sends.
  bool get refused => const {'presence', 'update', 'mailbox', 'not_accepted'}.contains(outcome);
}

/// The reply to `typing`.
final class TypingReply extends Reply {
  const TypingReply(this.info);
  final TypingInfo info;
}

/// A contact types now, or stopped (owner subscriptions only).
final class TypingEvent extends XEvent {
  const TypingEvent(this.info);
  final TypingInfo info;
}
