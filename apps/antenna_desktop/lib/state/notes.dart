// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self (CONTROL §46, D-196; experimental), as Signal's Note to Self, Telegram's Saved Messages and WhatsApp's
// "message yourself": a chat with oneself, pinned at the top of Chats. The daemon has the notes (`notes`) and says when
// one was added here or came from another own device, or its file arrived (the `note` event); the window keeps what it
// read and asks again on an event. Texts go with `note_add`; photos, voice messages and files with `note_file`, which
// keeps the daemon's own copy (no check and no accept: they are the owner's own). The owner's own devices (contacts at
// level 5 whose nodes take notes) get every new note; the header says how many there are.
//
// A note's actions are every chat's (T-30, `message_actions.dart`): reply, copy, forward, select, select text, edit and
// delete. Since D-216 the daemon keeps a note's edit, the note it answers and its deletion and sends them to every own
// device (`note_edit`, `note_add.reply_to`, `note_delete`), so they show the same on the phone and the computer. Before
// that the window kept edits and quotes in `notes_local.json` ([NotesLocalStore]) on one device only: what is there
// moves to the daemon once (`note_edit`), and the file goes; nothing writes it any more.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../host/voice_notes.dart';
import '../protocol/x_control.dart';
import 'message_actions.dart' show quoteSnippet;

/// What a device kept of a note's actions before D-216: its edited words and when, the note it answers.
@immutable
final class NoteLocal {
  const NoteLocal({this.text, this.editedMs, this.replyTo, this.replySnippet});

  factory NoteLocal.fromJson(Object? j) {
    if (j is! Map) return const NoteLocal();
    String? s(String k) => j[k] is String ? j[k] as String : null;
    return NoteLocal(
      text: s('text'),
      editedMs: j['edited_ms'] is int ? j['edited_ms'] as int : null,
      replyTo: s('reply_to'),
      replySnippet: s('reply_snippet'),
    );
  }

  final String? text;
  final int? editedMs;
  final String? replyTo;
  final String? replySnippet;

  Map<String, Object?> toJson() => {
        if (text != null) 'text': text,
        if (editedMs != null) 'edited_ms': editedMs,
        if (replyTo != null) 'reply_to': replyTo,
        if (replySnippet != null) 'reply_snippet': replySnippet,
      };
}

/// `notes_local.json`, next to `chat_prefs.json`: the edits and quotes of notes a window kept on its own device before
/// D-216. Read once to move them to the daemon ([NotesMixin.refreshNotes]), then removed; never written again. A missing
/// or corrupt file is empty (the notes themselves are the daemon's).
class NotesLocalStore {
  NotesLocalStore(this.path);
  final String path;

  static NotesLocalStore? forEnv(Map<String, String> env, {bool? macos}) {
    final home = env['HOME'] ?? '';
    if (home.isEmpty) return null;
    final String base;
    if (macos ?? Platform.isMacOS) {
      base = '$home/Library/Application Support/Antenna';
    } else {
      final xdg = env['XDG_CONFIG_HOME'];
      base = (xdg != null && xdg.startsWith('/')) ? '$xdg/antenna' : '$home/.config/antenna';
    }
    return NotesLocalStore('$base/notes_local.json');
  }

  Map<String, NoteLocal> load() {
    try {
      final j = json.decode(File(path).readAsStringSync());
      if (j is! Map) return {};
      return {for (final e in j.entries) if (e.key is String) '${e.key}': NoteLocal.fromJson(e.value)};
    } on Object {
      return {};
    }
  }

  /// What is left to move ([left] empty: the file goes).
  void keepOnly(Map<String, NoteLocal> left) {
    try {
      final f = File(path);
      if (left.isEmpty) {
        if (f.existsSync()) f.deleteSync();
        return;
      }
      final tmp = File('$path.tmp')..writeAsStringSync(json.encode({for (final e in left.entries) e.key: e.value.toJson()}));
      tmp.renameSync(f.path);
    } on Object catch (e) {
      debugPrint('notes_local: $e');
    }
  }
}

mixin NotesMixin on ChangeNotifier {
  XDaemon get daemon;
  int get daemonProto;
  void safeNotify();
  void daemonFailed(Object e);

  /// The daemon keeps notes (`null`: not asked yet; `false`: a daemon from before them, which hides the chat).
  bool? notesSupported;

  /// The notes the window read, oldest first (all of them, or those matching [notesQuery]).
  List<NoteInfo> notes = const [];

  /// How many own devices new notes go to now.
  int noteDevices = 0;

  /// Note to Self is on screen (the phone's chat page or the right pane).
  bool notesOpen = false;

  /// The search in the chat's header; empty: every note.
  String notesQuery = '';

  /// Texts and files being sent now: the composer stays usable and the list shows them once the daemon answers.
  int notesSending = 0;

  /// How many notes are read at a time.
  static const notesPage = 1000;

  Future<void>? _reading;
  bool _again = false;

  /// The latest note, for the chat list's row (whatever the search).
  NoteInfo? lastNote;

  /// The file a window kept edits and quotes of notes in before D-216; `null`: none (tests, no home folder).
  NotesLocalStore? notesLocalStore;
  bool _moved = false;

  NoteInfo? _note(String id) => notes.where((x) => x.id == id).firstOrNull;

  /// A note's words as the daemon has them now (edited on any own device, or as written).
  String? noteText(NoteInfo n) => n.text;

  /// When note [id]'s words were last edited, on any own device.
  int? noteEditedMs(String id) => _note(id)?.editedMs;

  /// The note [id] answers, as a quote: the answered note's words when it is here, else the start sent with the quote.
  ReplyView? noteReply(String id) {
    final r = _note(id)?.reply;
    if (r == null) return null;
    final here = _note(r.id);
    final words = here == null ? null : (noteText(here) ?? here.file?.name);
    return ReplyView(
      id: r.id,
      snippet: quoteSnippet(words ?? r.snippet),
      own: true,
      found: here != null,
    );
  }

  /// Note [id]'s new words, on every own device (`note_edit`). Returns the error, or `null`.
  Future<Object?> editNote(String id, String text) async {
    try {
      final n = await daemon.noteEdit(id, text: text);
      if (notesQuery.isEmpty) _put(n);
      safeNotify();
      return null;
    } on XClientException catch (e) {
      if (e is XDaemonUnreachable) daemonFailed(e);
      return e;
    }
  }

  /// The edits and quotes a window kept in `notes_local.json` before D-216 go to the daemon once, then the file goes.
  /// A note that is no longer here drops its entry; anything else keeps it for the next read.
  Future<void> _moveLocal() async {
    final store = notesLocalStore;
    if (_moved || store == null) return;
    _moved = true;
    final all = store.load();
    if (all.isEmpty) {
      store.keepOnly(const {});
      return;
    }
    final left = <String, NoteLocal>{};
    var changed = false;
    for (final e in all.entries) {
      final here = _note(e.key);
      final text = e.value.text != null && e.value.text != here?.text ? e.value.text : null;
      final to = here?.reply == null ? e.value.replyTo : null;
      if (text == null && to == null) continue;
      try {
        await daemon.noteEdit(e.key, text: text, replyTo: to);
        changed = true;
      } on XControlException catch (x) {
        if (x.code != XErrorCode.notFound && x.code != XErrorCode.badRequest) left[e.key] = e.value;
      } on XClientException {
        left[e.key] = e.value;
      }
    }
    store.keepOnly(left);
    if (changed) unawaited(refreshNotes());
  }

  /// Where note [id]'s file is on this device.
  String? notePath(String id) {
    final f = notes.where((x) => x.id == id).firstOrNull?.file;
    return f != null && f.saved ? f.path : null;
  }

  DateTime now();

  /// Asks the daemon for the notes (the search applied). A daemon without notes (`unknown_command`, or older than
  /// x-control/9) is not asked again until the next daemon. Reads coalesce: a call while one runs reads once more after
  /// it.
  Future<void> refreshNotes() {
    if (daemonProto < 9 || notesSupported == false) return Future.value();
    if (_reading != null) {
      _again = true;
      return _reading!;
    }
    return _reading = _read().whenComplete(() {
      _reading = null;
      if (_again) {
        _again = false;
        unawaited(refreshNotes());
      }
    });
  }

  Future<void> _read() async {
    try {
      final q = notesQuery.trim();
      final r = await daemon.notes(query: q.isEmpty ? null : q, limit: notesPage);
      notesSupported = true;
      notes = r.notes;
      noteDevices = r.devices;
      if (r.changes && q.isEmpty) unawaited(_moveLocal());
      if (q.isEmpty) {
        lastNote = r.notes.isEmpty ? null : r.notes.last;
      } else if (lastNote == null) {
        final all = await daemon.notes(limit: 1);
        lastNote = all.notes.isEmpty ? null : all.notes.last;
      }
      safeNotify();
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand ||
          e.code == XErrorCode.notImplemented ||
          e.code == XErrorCode.badRequest) {
        notesSupported = false;
        safeNotify();
        return;
      }
      if (e.code == XErrorCode.loginRequired || e.code == XErrorCode.locked) daemonFailed(e);
    } on XClientException catch (e) {
      daemonFailed(e);
    }
  }

  /// Another daemon, locked keys: nothing is known any more.
  void clearNotes() {
    notesSupported = null;
    notes = const [];
    lastNote = null;
    noteDevices = 0;
    notesOpen = false;
    notesQuery = '';
    _moved = false;
  }

  /// Something else opened in the conversation's place.
  void closeNotes() {
    if (!notesOpen) return;
    notesOpen = false;
    if (notesQuery.isNotEmpty) {
      notesQuery = '';
      unawaited(refreshNotes());
    }
  }

  /// The `note` event: the note that came with it is shown at once; the list is read again either way (a note from
  /// another device, a file that arrived).
  void onNoteEvent(NoteEvent e) {
    final n = e.note;
    if (e.change == 'deleted') {
      notes = [for (final x in notes) if (x.id != e.id) x];
      if (lastNote?.id == e.id) lastNote = notes.isEmpty ? null : notes.last;
    } else if (n != null) {
      if (notesQuery.isEmpty) _put(n);
      if (lastNote == null || n.seq >= lastNote!.seq) lastNote = n;
    }
    safeNotify();
    unawaited(refreshNotes());
  }

  void _put(NoteInfo n) {
    final i = notes.indexWhere((x) => x.id == n.id);
    if (i >= 0) {
      notes = [...notes]..[i] = n;
    } else {
      notes = [...notes, n]..sort((a, b) => a.seq.compareTo(b.seq));
    }
    if (lastNote == null || n.seq >= lastNote!.seq) lastNote = n;
  }

  /// The search in the header changed.
  void searchNotes(String q) {
    if (q == notesQuery) return;
    notesQuery = q;
    unawaited(refreshNotes());
  }

  /// A text note; [replyTo]: the note it answers, quoted on every own device. A daemon from before D-216 refuses the
  /// quote (`bad_request`): the note then goes without it. Returns the error, or `null`.
  Future<Object?> sendNoteText(String text, {String? replyTo}) async {
    notesSending++;
    safeNotify();
    try {
      NoteInfo n;
      try {
        n = await daemon.noteAdd(text, replyTo: replyTo);
      } on XControlException catch (e) {
        if (replyTo == null || e.code != XErrorCode.badRequest) rethrow;
        n = await daemon.noteAdd(text);
      }
      if (notesQuery.isEmpty) _put(n);
      return null;
    } on XClientException catch (e) {
      if (e is XDaemonUnreachable || (e is XControlException && e.code == XErrorCode.loginRequired)) {
        daemonFailed(e);
      }
      return e;
    } finally {
      notesSending--;
      safeNotify();
    }
  }

  /// Photos, voice messages and files as notes, one by one in the order given ([name]: the name to keep for a single
  /// file, such as a voice message's). Returns the errors by path.
  Future<Map<String, Object>> sendNoteFiles(List<String> paths, {String? name}) async {
    final failed = <String, Object>{};
    for (final p in paths) {
      notesSending++;
      safeNotify();
      try {
        final n = await daemon.noteFile(p, name: paths.length == 1 ? name : null);
        if (notesQuery.isEmpty) _put(n);
      } on XClientException catch (e) {
        failed[p] = e;
        if (e is XDaemonUnreachable) daemonFailed(e);
      } finally {
        notesSending--;
        safeNotify();
      }
    }
    return failed;
  }

  /// Saves the voice message recorded at [path] as a note (D-218): a note's file like any other, and its length and
  /// [waveform] kept by the note's ID for this device's own bubble, as a sent voice message's are ([VoiceFolder]).
  /// The daemon keeps its own copy, so the take goes once saved. Returns the error, or `null`.
  Future<Object?> sendNoteVoice(String path, {required int durationMs, required List<int> waveform}) async {
    notesSending++;
    safeNotify();
    try {
      final n = await daemon.noteFile(path);
      VoiceFolder.instance?.keepInfo(n.id, durationMs: durationMs, waveform: waveform);
      VoiceFolder.instance?.discard(path);
      if (notesQuery.isEmpty) _put(n);
      return null;
    } on XClientException catch (e) {
      if (e is XDaemonUnreachable) daemonFailed(e);
      return e;
    } finally {
      notesSending--;
      safeNotify();
    }
  }

  /// Removes a note from this device and every own device that takes note changes. Returns the error, or `null`.
  Future<Object?> deleteNote(String id) async {
    try {
      await daemon.noteDelete(id);
      notes = [for (final x in notes) if (x.id != id) x];
      if (lastNote?.id == id) lastNote = notes.isEmpty ? null : notes.last;
      safeNotify();
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }
}
