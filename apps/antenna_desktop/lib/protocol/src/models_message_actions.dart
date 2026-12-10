// SPDX-License-Identifier: AGPL-3.0-only
// Message actions (x-control/9 additions, CONTROL §49, PROTOCOL §34, D-215): a reply's quote, the forwarded mark, an
// edit and a deletion, as the daemon keeps them for the history of a chat and of a group, the `message_changed` reply
// and event, and the `forwarded` reply. A part of models.dart. An older daemon omits every field: no quote, no mark,
// never edited, never deleted.

part of 'models.dart';

/// The message a reply quotes, as the history carries it.
final class ReplyView {
  const ReplyView({required this.id, required this.snippet, this.own = false, this.found = false, this.author, this.contact});

  factory ReplyView.fromJson(Json j) => ReplyView(
        id: _str(j, 'id'),
        snippet: _optStr(j, 'snippet') ?? '',
        own: _bool(j, 'own'),
        found: _bool(j, 'found'),
        author: _optStr(j, 'author'),
        contact: _optStr(j, 'contact'),
      );

  /// `{id, snippet, …}`, anything else is no quote.
  static ReplyView? parse(Object? v) {
    if (v is! Map<String, Object?> || v['id'] is! String) return null;
    try {
      return ReplyView.fromJson(v);
    } on XProtocolException {
      return null;
    }
  }

  /// The quoted message (hex).
  final String id;

  /// A short start of its text, as the sender wrote it: contact data, plain text.
  final String snippet;

  /// The quoted message is this node's own.
  final bool own;

  /// It is in this chat's history here: a tap on the quote goes to it.
  final bool found;

  /// Groups: who wrote it (member hex), and the contact this node has a link with for them.
  final String? author;
  final String? contact;

  @override
  bool operator ==(Object other) =>
      other is ReplyView &&
      other.id == id &&
      other.snippet == snippet &&
      other.own == own &&
      other.found == found &&
      other.author == author &&
      other.contact == contact;

  @override
  int get hashCode => Object.hash(id, snippet, own, found, author, contact);
}

/// What changed about one message: edited (its newest [text]), deleted for everyone, or deleted for this device only
/// ([hidden]). The `message_changed` reply and event.
final class MessageChanged {
  const MessageChanged({
    required this.id,
    this.contact,
    this.linkId,
    this.group,
    this.text,
    this.editedMs,
    this.deleted = false,
    this.hidden = false,
  });

  factory MessageChanged.fromJson(Json j) => MessageChanged(
        id: _str(j, 'id'),
        contact: _optStr(j, 'contact'),
        linkId: _optStr(j, 'link_id'),
        group: _optStr(j, 'group'),
        text: _optStr(j, 'text'),
        editedMs: _optInt(j, 'edited_ms'),
        deleted: _bool(j, 'deleted'),
        hidden: _bool(j, 'hidden'),
      );

  final String id;

  /// A chat with a contact: its label and link.
  final String? contact;
  final String? linkId;

  /// A group (hex).
  final String? group;

  /// The newest text, when edited.
  final String? text;
  final int? editedMs;
  final bool deleted;
  final bool hidden;
}

/// The reply to `message_edit` and `message_delete`.
final class MessageChangedReply extends Reply {
  const MessageChangedReply(this.info);
  final MessageChanged info;
}

/// A message of a chat or a group was edited or deleted, by the owner on any device or by its author (owner
/// subscriptions only).
final class MessageChangedEvent extends XEvent {
  const MessageChangedEvent(this.info);
  final MessageChanged info;
}

/// The reply to `forward`: the new message, in the chat or group it went to.
final class ForwardedReply extends Reply {
  const ForwardedReply({required this.id, this.contact, this.group});

  factory ForwardedReply.fromJson(Json j) =>
      ForwardedReply(id: _optStr(j, 'id') ?? '', contact: _optStr(j, 'contact'), group: _optStr(j, 'group'));

  final String id;
  final String? contact;
  final String? group;
}
