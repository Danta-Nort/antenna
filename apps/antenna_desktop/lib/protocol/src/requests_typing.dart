// SPDX-License-Identifier: AGPL-3.0-only
// "Typing" (x-control/9, CONTROL §52, D-231): a part of requests.dart. An owner command (an owner session, no
// password); none reaches agents. A daemon without it answers `unknown_command`.

part of 'requests.dart';

/// The owner types to [contact] ([on]) or stopped. Reply: `typing` with its outcome, at once.
final class TypingRequest extends XRequest {
  const TypingRequest({required this.contact, required this.on});
  final String contact;
  final bool on;
  @override
  String get cmd => 'typing';
  @override
  Json get fields => {'contact': contact, 'on': on};
}
