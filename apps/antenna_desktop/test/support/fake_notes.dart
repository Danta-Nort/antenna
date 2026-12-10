// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's Note to Self (x-control/9 additions, CONTROL §46, D-196). The notes are set by the test (or added
// by the window's commands, as the daemon keeps them on this node: a text as it is, a file as the daemon's own copy,
// "saved" at once); a search keeps the notes whose text or file name has the words, as the daemon's does. A fake
// older than v9, or one without [FakeNotes.notesEnabled] (a daemon built before notes), refuses every command as an
// unknown variant. Since D-216 a note keeps its edit and the note it answers (`note_edit`, `note_add.reply_to`); a fake
// with [FakeNotes.noteChanges] off plays a daemon from before that (`note_edit` unknown, `reply_to` a bad request).
// [FakeNotes.changeFromOtherDevice] plays what the daemon does when another own device edits, quotes or deletes a note.

import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';

import 'fixtures.dart' show fixedNow;

String _hex(int n) => n.toRadixString(16).padLeft(32, '0');

/// The daemon's own copy of a note's file, as the real one keeps it: a voice or video message's take (the app's
/// `rec/` folder, which the app deletes once the note is saved) is copied beside that folder, in the test's own
/// temporary one; any other file is kept where it is.
String _keep(String path, String name) {
  final i = path.indexOf('/rec/');
  if (i < 0 || !File(path).existsSync()) return path;
  final to = File('${path.substring(0, i)}/daemon-notes/$name')..createSync(recursive: true);
  return File(path).copySync(to.path).path;
}

/// A text note of the demo, [minutesAgo] before the fixed "now".
NoteInfo demoNote(int n, String text, {int minutesAgo = 0, String? from, int synced = 0}) => NoteInfo(
      id: _hex(n),
      seq: n,
      ts: fixedNow.millisecondsSinceEpoch - minutesAgo * 60000,
      kind: 'text',
      text: text,
      from: from,
      synced: synced,
    );

mixin FakeNotes {
  // From FakeDaemon.
  List<String> get calls;
  int get protoVersion;

  /// This daemon keeps notes (with `protoVersion` 9). Off by default, so the frames and scenarios made before Note to
  /// Self keep their chat lists; its own tests turn it on.
  bool notesEnabled = false;

  /// The notes, oldest first.
  final List<NoteInfo> noteList = [];

  /// How many own devices take notes.
  int noteDeviceCount = 0;

  /// `note_file` requests as the window sent them.
  final List<NoteFileRequest> noteFileSends = [];

  /// This daemon keeps edits, quotes and deletions of notes and sends them to every own device (D-216).
  bool noteChanges = true;

  /// `note_edit` requests as the window sent them.
  final List<NoteEditRequest> noteEdits = [];

  /// The note [id] as it is now, with [text], an edit time and a quote changed.
  NoteInfo _changed(NoteInfo n, {String? text, int? editedMs, NoteReplyInfo? reply}) => NoteInfo(
        id: n.id,
        seq: n.seq,
        ts: n.ts,
        kind: n.kind,
        text: text ?? n.text,
        file: n.file,
        from: n.from,
        synced: n.synced,
        editedMs: editedMs ?? n.editedMs,
        reply: n.reply ?? reply,
      );

  NoteReplyInfo? _quote(String? to) {
    if (to == null) return null;
    final n = noteList.where((x) => x.id == to).firstOrNull;
    if (n == null) throw const XControlException(XErrorCode.notFound, 'no such note to answer');
    return NoteReplyInfo(id: to, snippet: n.text ?? n.file?.name ?? '', found: true);
  }

  /// Another own device edited ([text]), quoted ([replyTo]) or deleted note [id]: the daemon applies it and says so
  /// with the `note` event, as a real one does with a `note_change` that arrived (PROTOCOL §33.1).
  NoteEvent changeFromOtherDevice(String id, {String? text, String? replyTo, bool deleted = false}) {
    final i = noteList.indexWhere((x) => x.id == id);
    if (deleted) {
      if (i >= 0) noteList.removeAt(i);
      return NoteEvent(id: id, change: 'deleted');
    }
    noteList[i] = _changed(noteList[i],
        text: text, editedMs: text == null ? null : fixedNow.millisecondsSinceEpoch, reply: _quote(replyTo));
    return NoteEvent(id: id, change: 'edited');
  }

  int _noteSeq = 1000;

  NoteInfo _added(NoteInfo n) {
    noteList.add(n);
    return n;
  }

  Future<Reply> notesCall(NoteRequest r) async {
    if (protoVersion < 9 || !notesEnabled) {
      throw XControlException(XErrorCode.unknownCommand, 'unknown variant `${r.cmd}`');
    }
    final now = fixedNow.millisecondsSinceEpoch;
    switch (r) {
      case NotesRequest(:final query):
        final q = query?.trim().toLowerCase() ?? '';
        bool hit(NoteInfo n) =>
            q.isEmpty || (n.text?.toLowerCase().contains(q) ?? false) || (n.file?.name.toLowerCase().contains(q) ?? false);
        return NotesReply(
            notes: [for (final n in noteList) if (hit(n)) n],
            more: false,
            devices: noteDeviceCount,
            changes: noteChanges);
      case NoteAddRequest(:final text, :final replyTo):
        if (text.isEmpty) throw const XControlException(XErrorCode.badRequest, 'text must be 1..65536 bytes');
        if (replyTo != null && !noteChanges) {
          throw const XControlException(XErrorCode.badRequest, 'unknown field `reply_to`');
        }
        final reply = _quote(replyTo);
        final s = ++_noteSeq;
        return NoteReply(_added(
            NoteInfo(id: _hex(s), seq: s, ts: now, kind: 'text', text: text, synced: noteDeviceCount, reply: reply)));
      case NoteEditRequest(:final id, :final text, :final replyTo):
        if (!noteChanges) throw XControlException(XErrorCode.unknownCommand, 'unknown variant `${r.cmd}`');
        final i = noteList.indexWhere((x) => x.id == id);
        if (i < 0) throw const XControlException(XErrorCode.notFound, 'no such note');
        noteEdits.add(r);
        noteList[i] = _changed(noteList[i], text: text, editedMs: text == null ? null : now, reply: _quote(replyTo));
        return NoteReply(noteList[i]);
      case NoteFileRequest(:final path, :final name):
        noteFileSends.add(r);
        final s = ++_noteSeq;
        final base = name ?? path.split('/').last;
        final lower = base.toLowerCase();
        final mime = lower.endsWith('.png')
            ? 'image/png'
            : (lower.endsWith('.jpg') || lower.endsWith('.jpeg'))
                ? 'image/jpeg'
                : lower.endsWith('.m4a')
                    ? 'audio/mp4'
                    : lower.endsWith('.mp4')
                        ? 'video/mp4'
                        : 'application/octet-stream';
        return NoteReply(_added(NoteInfo(
          id: _hex(s),
          seq: s,
          ts: now,
          kind: 'file',
          file: NoteFileInfo(name: base, size: 70, mime: mime, state: 'saved', path: _keep(path, '$s-$base')),
          synced: noteDeviceCount,
        )));
      case NoteDeleteRequest(:final id):
        final n = noteList.where((x) => x.id == id).firstOrNull;
        if (n == null) throw const XControlException(XErrorCode.notFound, 'no such note');
        noteList.remove(n);
        return NoteReply(n);
    }
  }
}
