// SPDX-License-Identifier: AGPL-3.0-only
// Message actions (x-control/9 additions, CONTROL §49, PROTOCOL §34, D-215): edit, delete and forward a message of a
// chat or a group. A part of requests.dart. Owner commands (an owner session, no password); an agent has its own,
// narrower ones (only its own messages). A daemon from before them answers `unknown_command`.

part of 'requests.dart';

/// The requests of this file, for a test daemon to route.
sealed class MessageActionRequest extends XRequest {
  const MessageActionRequest();
}

/// The chat fields: a contact (label or link ID) or a group (hex), exactly one.
Json _chatFields(String? contact, String? group) => {'contact': ?contact, 'group': ?group};

/// Edit the owner's own text [id] to [text] (within 24 hours of sending it). Reply: `message_changed`.
final class MessageEditRequest extends MessageActionRequest {
  const MessageEditRequest({this.contact, this.group, required this.id, required this.text});
  final String? contact;
  final String? group;
  final String id;
  final String text;
  @override
  String get cmd => 'message_edit';
  @override
  Json get fields => {..._chatFields(contact, group), 'id': id, 'text': text};
}

/// Delete message [id]: for this device only, or for [everyone] (the owner's own, within 24 hours). Reply:
/// `message_changed`.
final class MessageDeleteRequest extends MessageActionRequest {
  const MessageDeleteRequest({this.contact, this.group, required this.id, required this.everyone});
  final String? contact;
  final String? group;
  final String id;
  final bool everyone;
  @override
  String get cmd => 'message_delete';
  @override
  Json get fields => {..._chatFields(contact, group), 'id': id, 'everyone': everyone};
}

/// Forward message [id] of a chat or a group to [toContact] or [toGroup]: a new message with the same content, marked
/// forwarded. Reply: `forwarded`.
final class ForwardRequest extends MessageActionRequest {
  const ForwardRequest({this.contact, this.group, required this.id, this.toContact, this.toGroup});
  final String? contact;
  final String? group;
  final String id;
  final String? toContact;
  final String? toGroup;
  @override
  String get cmd => 'forward';
  @override
  Json get fields => {..._chatFields(contact, group), 'id': id, 'to_contact': ?toContact, 'to_group': ?toGroup};
}
