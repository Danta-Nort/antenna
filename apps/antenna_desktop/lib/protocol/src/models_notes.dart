// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self (x-control/9 additions, CONTROL §46, D-196; experimental): a part of models.dart.

part of 'models.dart';

/// A note's file. [state]: `saved` ([path] holds it), `arriving` (from another own device, not here yet), `held` (this
/// device's check holds it in Files), `gone` (the copy was removed).
final class NoteFileInfo {
  const NoteFileInfo({
    required this.name,
    required this.size,
    required this.mime,
    required this.state,
    this.path,
    this.fileId,
    this.durationMs,
  });

  factory NoteFileInfo.fromJson(Json j) => NoteFileInfo(
        name: _optStr(j, 'name') ?? '',
        size: _optInt(j, 'size') ?? 0,
        mime: _optStr(j, 'mime') ?? 'application/octet-stream',
        state: _optStr(j, 'state') ?? 'arriving',
        path: _optStr(j, 'path'),
        fileId: _optStr(j, 'file_id'),
        durationMs: _optInt(j, 'duration_ms'),
      );

  final String name;
  final int size;
  final String mime;
  final String state;
  final String? path;
  final String? fileId;

  /// A voice or video message's length as this device's check read it (D-218), for a note from another own device;
  /// `null` from an older daemon and for the note this device wrote (its recording knows its own).
  final int? durationMs;

  bool get saved => state == 'saved' && path != null;
  bool get isAudio => mime.startsWith('audio/') || name.toLowerCase().endsWith('.m4a');
}

/// The note a note answers (D-216): its start as this device has it, and whether it is here to go to.
final class NoteReplyInfo {
  const NoteReplyInfo({required this.id, required this.snippet, this.found = false});

  factory NoteReplyInfo.fromJson(Json j) =>
      NoteReplyInfo(id: _str(j, 'id'), snippet: _optStr(j, 'snippet') ?? '', found: _bool(j, 'found'));

  final String id;
  final String snippet;
  final bool found;
}

/// One note. [from]: the own device it was written on (its contact label); `null` for this device. [synced]: for a
/// note written here, how many own devices it went to. [editedMs] and [reply] (D-216): its words were edited (on any own
/// device; [text] is the newest), and the note it answers.
final class NoteInfo {
  const NoteInfo({
    required this.id,
    required this.seq,
    required this.ts,
    required this.kind,
    this.text,
    this.file,
    this.from,
    this.synced = 0,
    this.editedMs,
    this.reply,
  });

  factory NoteInfo.fromJson(Json j) => NoteInfo(
        id: _str(j, 'id'),
        seq: _optInt(j, 'seq') ?? 0,
        ts: _optInt(j, 'ts') ?? 0,
        kind: _optStr(j, 'kind') ?? 'text',
        text: _optStr(j, 'text'),
        file: j['file'] is Map<String, Object?> ? NoteFileInfo.fromJson(_obj(j, 'file')) : null,
        from: _optStr(j, 'from'),
        synced: _optInt(j, 'synced') ?? 0,
        editedMs: _optInt(j, 'edited_ms'),
        reply: j['reply'] is Map<String, Object?> ? NoteReplyInfo.fromJson(_obj(j, 'reply')) : null,
      );

  final String id;
  final int seq;
  final int ts;
  final String kind;
  final String? text;
  final NoteFileInfo? file;
  final String? from;
  final int synced;
  final int? editedMs;
  final NoteReplyInfo? reply;

  DateTime get at => DateTime.fromMillisecondsSinceEpoch(ts);
}

/// `notes`: oldest first; [devices] is how many own devices notes go to now; [changes]: the daemon keeps edits, quotes
/// and deletions of notes and sends them to every own device (D-216; false from an older daemon).
final class NotesReply extends Reply {
  const NotesReply({required this.notes, required this.more, required this.devices, this.changes = false});

  factory NotesReply.fromJson(Json j) => NotesReply(
        notes: [for (final n in _list(j, 'notes')) NoteInfo.fromJson(n)],
        more: _bool(j, 'more'),
        devices: _optInt(j, 'devices') ?? 0,
        changes: _bool(j, 'changes'),
      );

  final List<NoteInfo> notes;
  final bool more;
  final int devices;
  final bool changes;
}

/// `note_add`, `note_file`, `note_edit`, `note_delete`: one note.
final class NoteReply extends Reply {
  const NoteReply(this.note);
  final NoteInfo note;
}

/// `note`: a note was added here or came from another own device (`added`), its file arrived (`file`), its words or
/// quote changed here or on another own device (`edited`, D-216), or it was deleted here or there (`deleted`).
final class NoteEvent extends XEvent {
  const NoteEvent({required this.id, required this.change, this.note});

  factory NoteEvent.fromJson(Json j) => NoteEvent(
        id: _optStr(j, 'id') ?? '',
        change: _optStr(j, 'change') ?? '',
        note: j['note'] is Map<String, Object?> ? NoteInfo.fromJson(_obj(j, 'note')) : null,
      );

  final String id;
  final String change;
  final NoteInfo? note;
}
