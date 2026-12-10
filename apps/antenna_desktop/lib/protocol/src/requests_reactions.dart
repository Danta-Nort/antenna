// SPDX-License-Identifier: AGPL-3.0-only
// Reactions (x-control/9, CONTROL §47, PROTOCOL §32, D-195): a part of requests.dart. An owner command (an owner
// session, no password); none reaches agents. A daemon without reactions answers `unknown_command`.

part of 'requests.dart';

/// Put [emoji] under the message [id] of [contact], replace the owner's reaction, or take it back (`emoji: null`).
/// Reply: `reactions`; `forbidden` when the contact's Antenna does not take reactions yet.
final class ReactRequest extends XRequest {
  const ReactRequest({required this.contact, required this.id, required this.emoji});
  final String contact;
  final String id;
  final String? emoji;
  @override
  String get cmd => 'react';
  @override
  Json get fields => {'contact': contact, 'id': id, 'emoji': emoji};
}
