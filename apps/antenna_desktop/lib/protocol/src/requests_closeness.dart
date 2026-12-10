// SPDX-License-Identifier: AGPL-3.0-only
// Closeness and the wake signal (x-control/9, CONTROL §42, PROTOCOL §30, D-174; experimental): a part of
// requests.dart. Every one is an owner command (an owner session, no password: none sets a trust level); none reaches
// agents (SPEC §9: a wake is a person's act). A daemon without closeness answers `unknown_command` (or `bad_request`
// from its strict parser); the window sends none of them unless the daemon reports a contact's `closeness`.

part of 'requests.dart';

/// Any request of this file (the fake daemon routes them together).
sealed class ClosenessRequest extends XRequest {
  const ClosenessRequest();
}

/// Keep [contact] at [level] ([Closeness]). Reply: `contacts` with that contact.
final class ClosenessSetRequest extends ClosenessRequest {
  const ClosenessSetRequest({required this.contact, required this.level});
  final String contact;
  final String level;
  @override
  String get cmd => 'closeness_set';
  @override
  Json get fields => {'contact': contact, 'level': level};
}

/// Wake [contact] ([RingKind.wake] or [RingKind.sos]). Reply: `ring_state`; `forbidden` when the contact does not let
/// this side wake it, `rate_limited` past this side's own count.
final class RingSendRequest extends ClosenessRequest {
  const RingSendRequest({required this.contact, required this.kind});
  final String contact;
  final String kind;
  @override
  String get cmd => 'ring_send';
  @override
  Json get fields => {'contact': contact, 'kind': kind};
}

/// Answer the wake [id] of [contact] that rang here ([RingAnswer]). Reply: `ring_state`.
final class RingAnswerRequest extends ClosenessRequest {
  const RingAnswerRequest({required this.contact, required this.id, required this.answer});
  final String contact;
  final String id;
  final String answer;
  @override
  String get cmd => 'ring_answer';
  @override
  Json get fields => {'contact': contact, 'id': id, 'answer': answer};
}

/// Where the wake signal stands with [contact]. Reply: `ring_state`.
final class RingStateRequest extends ClosenessRequest {
  const RingStateRequest(this.contact);
  final String contact;
  @override
  String get cmd => 'ring_state';
  @override
  Json get fields => {'contact': contact};
}
