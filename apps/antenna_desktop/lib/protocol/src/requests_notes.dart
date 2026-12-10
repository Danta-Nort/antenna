// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self (x-control/9 additions, CONTROL §46, D-196; experimental): a part of requests.dart. Owner commands with
// the owner's session and no password, like `send`; no agent connection has any of them. A daemon from before notes
// answers `unknown_command`.

part of 'requests.dart';

/// Every notes command (the fake daemon routes them by this type).
sealed class NoteRequest extends XRequest {
  const NoteRequest();
}

/// The notes, oldest first; [query] keeps only those whose text or file name contains it.
final class NotesRequest extends NoteRequest {
  const NotesRequest({this.query, this.before, this.limit});
  final String? query;
  final int? before;
  final int? limit;
  @override
  String get cmd => 'notes';
  @override
  Json get fields => {
        if (query != null && query!.isNotEmpty) 'query': query,
        if (before != null) 'before': before,
        if (limit != null) 'limit': limit,
      };
}

/// A text note: 1…65,536 bytes; [replyTo]: the note it answers (D-216), quoted on every own device.
final class NoteAddRequest extends NoteRequest {
  const NoteAddRequest(this.text, {this.replyTo});
  final String text;
  final String? replyTo;
  @override
  String get cmd => 'note_add';
  @override
  Json get fields => {'text': text, if (replyTo != null) 'reply_to': replyTo};
}

/// A note's new words and/or the note it answers (D-216), on every own device; a daemon before it answers
/// `unknown_command`.
final class NoteEditRequest extends NoteRequest {
  const NoteEditRequest(this.id, {this.text, this.replyTo});
  final String id;
  final String? text;
  final String? replyTo;
  @override
  String get cmd => 'note_edit';
  @override
  Json get fields => {'id': id, if (text != null) 'text': text, if (replyTo != null) 'reply_to': replyTo};
}

/// A photo, voice message or file as a note: the daemon keeps its own copy, so [path] may be a temporary file.
final class NoteFileRequest extends NoteRequest {
  const NoteFileRequest(this.path, {this.name});
  final String path;
  final String? name;
  @override
  String get cmd => 'note_file';
  @override
  Json get fields => {'path': path, if (name != null) 'name': name};
}

/// Remove a note from this device and every own device that takes note changes (D-216).
final class NoteDeleteRequest extends NoteRequest {
  const NoteDeleteRequest(this.id);
  final String id;
  @override
  String get cmd => 'note_delete';
  @override
  Json get fields => {'id': id};
}
