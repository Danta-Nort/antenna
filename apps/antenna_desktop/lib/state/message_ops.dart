// SPDX-License-Identifier: AGPL-3.0-only
// What the message actions do (T-30, D-215, CONTROL §49): the reply being written (the composer's quote bar), the
// message being edited, selection mode, and the daemon's `message_edit`, `message_delete` and `forward`, for a chat
// with a contact and for a group through the same calls. The window shows what the daemon says: an edit or a deletion
// shows at once and is put back when the daemon refuses; the `message_changed` event brings the other side's and the
// owner's other devices' changes. Which actions a message offers is message_actions.dart's one table; no text lives
// here (the screen words a refusal).

import 'package:flutter/foundation.dart';

import '../host/outgoing_staging.dart';
import '../host/sent_files.dart';
import '../host/voice_notes.dart' show VoiceFolder;
import '../protocol/x_control.dart';
import 'app_model.dart' show ChatThread, EntryKind;
import 'files.dart' show OutgoingFile;
import 'message_actions.dart';

/// A chat a message is in: a contact's link or a group.
@immutable
final class MsgChat {
  const MsgChat.link(String this.linkId) : groupId = null;
  const MsgChat.group(String this.groupId) : linkId = null;

  /// Note to Self: the owner's chat with themselves (CONTROL §46); its actions reach every own device (D-216).
  const MsgChat.notes()
      : linkId = null,
        groupId = null;
  final String? linkId;
  final String? groupId;

  bool get isGroup => groupId != null;
  bool get isNotes => linkId == null && groupId == null;

  /// One key for maps of chats.
  String get key => linkId != null ? 'link:$linkId' : (groupId != null ? 'group:$groupId' : 'notes');

  /// The daemon's chat fields.
  MessageChat get wire => (contact: linkId, group: groupId);

  @override
  bool operator ==(Object other) => other is MsgChat && other.linkId == linkId && other.groupId == groupId;

  @override
  int get hashCode => Object.hash(linkId, groupId);
}

/// One message as its actions see it: where it is, what it is, whose it is.
@immutable
final class MessageTarget {
  const MessageTarget({
    required this.chat,
    required this.id,
    required this.kind,
    required this.chatKind,
    required this.mine,
    required this.sentAt,
    this.text = '',
    this.byMyAgent = false,
    this.onDaemon = true,
    this.fileId,
    this.author,
    this.contact,
  });

  final MsgChat chat;
  final String id;
  final MsgKind kind;
  final ChatKind chatKind;
  final bool mine;
  final DateTime sentAt;

  /// A text's words (copied, quoted, edited); empty for a file.
  final String text;
  final bool byMyAgent;
  final bool onDaemon;

  /// A file's record (its photo, voice message or document).
  final String? fileId;

  /// Groups: who wrote it (member hex) and the contact this node has for them.
  final String? author;
  final String? contact;

  /// The facts of the one table at [now].
  MessageFacts facts(DateTime now) => MessageFacts(
        kind: kind,
        chat: chatKind,
        mine: mine,
        sentAt: sentAt,
        now: now,
        onDaemon: onDaemon,
        byMyAgent: byMyAgent,
        canReact: chat.linkId != null,
      );
}

/// The message a reply being written quotes: what the quote bar shows and the sent reply carries.
typedef QuoteDraft = ({MessageTarget target, String snippet});

/// Why a message action could not be done, for the screen to word.
enum MessageOpFailure {
  /// The daemon or the contact's Antenna is older than message actions.
  needsUpdate,

  /// Not this person's to change, or too late (24 hours).
  notAllowed,

  /// The message is not there any more (or a file no longer on this device).
  notFound,

  /// A received file that is not saved has not arrived or is not checked yet (D-216): it goes once it is checked.
  notReady,

  /// A received file that is not saved did not pass the check clean (D-216): it goes only once the person kept it.
  held,

  /// A forward the secret scanner stopped: what goes to a contact passes the same scanner as `send`, and only a send
  /// from the chat can ask the owner's approval.
  secret,

  /// A forward of a file to a contact at level 1, which exchanges no files.
  noFiles,

  /// Anything else (the connection, the daemon's own error).
  failed,
}

/// A refused message action.
final class MessageOpException implements Exception {
  const MessageOpException(this.reason, [this.cause]);
  final MessageOpFailure reason;
  final Object? cause;

  @override
  String toString() => 'MessageOpException($reason, $cause)';
}

/// A refused forward: the daemon's `forbidden` there is its secret scan and `denied` a target that takes no files, not
/// "too late to change" as for an edit or a deletion.
MessageOpFailure _forwardReasonOf(Object e) => switch (e) {
      XControlException(code: XErrorCode.forbidden) => MessageOpFailure.secret,
      XControlException(code: XErrorCode.denied) => MessageOpFailure.noFiles,
      _ => _reasonOf(e),
    };

MessageOpFailure _reasonOf(Object e) => switch (e) {
      XControlException(code: XErrorCode.unknownCommand || XErrorCode.notImplemented) => MessageOpFailure.needsUpdate,
      XControlException(code: XErrorCode.forbidden || XErrorCode.denied || XErrorCode.readOnly) =>
        MessageOpFailure.notAllowed,
      XControlException(code: XErrorCode.notFound) => MessageOpFailure.notFound,
      XControlException(code: XErrorCode.fileNotReady) => MessageOpFailure.notReady,
      XControlException(code: XErrorCode.fileHeld) => MessageOpFailure.held,
      _ => MessageOpFailure.failed,
    };

mixin MessageOpsMixin on ChangeNotifier {
  XDaemon get daemon;
  void safeNotify();
  Map<String, ChatThread> get chats;
  Map<String, List<GroupMessage>> get groupLines;
  Map<String, FileInfo> get files;
  String? localFileOf(FileInfo f);

  /// Forget where a sent file came from on this computer (`SentOrigins`), never the file itself.
  void forgetOrigin(String fileId);
  Future<void> shareFile(String linkId, String path,
      {String? approvalId, OutgoingFile? retry, bool staged = false, String? origin});
  Future<void> sendGroupMedia(String id, List<String> paths, {bool? original});
  Future<void> loadGroupMessages(String id);
  DateTime now();

  /// Note to Self (CONTROL §46, D-216): a note removed and its words changed on every own device, and where its file is.
  Future<Object?> deleteNote(String id);
  Future<Object?> editNote(String id, String text);
  String? notePath(String id);

  final Map<String, QuoteDraft> _quotes = {};
  final Map<String, MessageTarget> _edits = {};

  /// The chat in selection mode, and the messages selected there (in the order they were picked).
  MsgChat? selectionChat;
  final Map<String, MessageTarget> _selected = {};

  /// The reply being written in [chat], if any.
  QuoteDraft? quoteOf(MsgChat chat) => _quotes[chat.key];

  /// The message being edited in [chat], if any.
  MessageTarget? editOf(MsgChat chat) => _edits[chat.key];

  /// Reply to [t]: the composer of its chat shows the quote (an edit under way gives way to it).
  void startReply(MessageTarget t) {
    _edits.remove(t.chat.key);
    _quotes[t.chat.key] = (target: t, snippet: quoteSnippet(t.text));
    safeNotify();
  }

  void cancelReply(MsgChat chat) {
    if (_quotes.remove(chat.key) != null) safeNotify();
  }

  /// Edit [t] (an own text): the composer of its chat takes its words.
  void startEdit(MessageTarget t) {
    _quotes.remove(t.chat.key);
    _edits[t.chat.key] = t;
    safeNotify();
  }

  void cancelEdit(MsgChat chat) {
    if (_edits.remove(chat.key) != null) safeNotify();
  }

  /// Selection mode is on in [chat].
  bool selectingIn(MsgChat chat) => selectionChat == chat;
  bool isSelected(String id) => _selected.containsKey(id);
  List<MessageTarget> get selectedMessages => List.unmodifiable(_selected.values);

  /// Selection mode in [t]'s chat, with [t] selected, and with it [together]: the other photos of its album, which is
  /// one row on screen and is selected as one (T-41).
  void startSelection(MessageTarget t, {Iterable<MessageTarget> together = const []}) {
    if (selectionChat != t.chat) _selected.clear();
    selectionChat = t.chat;
    _selected[t.id] = t;
    for (final x in together) {
      if (x.chat == t.chat) _selected[x.id] = x;
    }
    safeNotify();
  }

  /// [t] (with [together], the rest of its album) in or out of the selection as one; the last one out ends selection
  /// mode.
  void toggleSelected(MessageTarget t, {Iterable<MessageTarget> together = const []}) {
    final all = [t, ...together];
    if (all.any((x) => _selected.containsKey(x.id))) {
      for (final x in all) {
        _selected.remove(x.id);
      }
      if (_selected.isEmpty) selectionChat = null;
    } else {
      for (final x in all) {
        _selected[x.id] = x;
      }
    }
    safeNotify();
  }

  void clearSelection() {
    if (selectionChat == null && _selected.isEmpty) return;
    selectionChat = null;
    _selected.clear();
    safeNotify();
  }

  /// Edit [t] to [text]: shown at once, put back when the daemon refuses (rethrown as [MessageOpException]).
  Future<void> editMessage(MessageTarget t, String text) async {
    final words = text.trim();
    if (words.isEmpty || words == t.text.trim()) {
      cancelEdit(t.chat);
      return;
    }
    if (t.chat.isNotes) {
      _edits.remove(t.chat.key);
      safeNotify();
      final e = await editNote(t.id, text);
      if (e != null) throw MessageOpException(_reasonOf(e), e);
      return;
    }
    final undo = _apply(t.chat, t.id, text: text, editedMs: now().millisecondsSinceEpoch);
    _edits.remove(t.chat.key);
    safeNotify();
    try {
      onMessageChanged(await daemon.messageEdit(t.chat.wire, t.id, text), chat: t.chat);
    } on Object catch (e) {
      undo?.call();
      safeNotify();
      throw MessageOpException(_reasonOf(e), e);
    }
  }

  /// Delete [targets]: for this device, or for [everyone]. Each goes on its own; the first refusal is rethrown after
  /// the rest were tried (what went stays gone).
  Future<void> deleteMessages(List<MessageTarget> targets, {required bool everyone}) async {
    MessageOpException? first;
    for (final t in targets) {
      // A note goes from every own device (CONTROL §46 `note_delete`, D-216): Note to Self has no "for me" and "for
      // everyone", its only side is the owner
      if (t.chat.isNotes) {
        final e = await deleteNote(t.id);
        if (e != null) {
          first ??= MessageOpException(_reasonOf(e), e);
        } else {
          // A voice message's length and waveform, kept by the note's ID
          VoiceFolder.instance?.dropSent(t.id);
        }
        continue;
      }
      final undo = everyone ? _apply(t.chat, t.id, deleted: true) : _hide(t.chat, t.id);
      safeNotify();
      try {
        onMessageChanged(await daemon.messageDelete(t.chat.wire, t.id, everyone: everyone), chat: t.chat);
        // The phone's own copy of a document it sent goes with the message (D-220)
        if (t.mine && t.fileId != null) SentFiles.instance?.drop(t.fileId!);
        // And what it kept of a voice message, a video message or a video it sent: by the offer's message ID, by the
        // file ID in a group. Whatever the daemon still holds is its own; a received file is never this side's to drop
        if (t.mine) {
          for (final key in {t.id, ?t.fileId}) {
            VoiceFolder.instance?.dropSent(key);
          }
          // A computer forgets where the person's file was; the file stays where it is
          if (t.fileId != null) forgetOrigin(t.fileId!);
        }
      } on Object catch (e) {
        undo?.call();
        safeNotify();
        first ??= MessageOpException(_reasonOf(e), e);
      }
    }
    if (first != null) throw first;
  }

  /// Forward [t] to [to]: the one path for every way into Forward (the message menu, selection, a file's own menu, the
  /// photo viewer). The daemon sends the content from what it keeps, a received file too when it is not saved, once its
  /// check passed it clean (D-216; otherwise `file_not_ready` or `file_held`, said in plain words). A daemon from before
  /// message actions forwards nothing itself: a text then goes as a new message and a file this device has goes as
  /// itself, without the mark (the person's choice still happens).
  Future<void> forwardMessage(MessageTarget t, MsgChat to) async {
    // A note is the owner's own words or file: it goes to the chat as a new message of the owner's (the daemon's
    // `forward` knows no notes)
    if (t.chat.isNotes) {
      try {
        final path = notePath(t.id);
        if (t.kind != MsgKind.text) {
          if (path == null) throw const MessageOpException(MessageOpFailure.notFound);
          // The note's file is the daemon's own copy, which `share_file` never reads: the window's staging copy goes
          final s = await OutgoingStaging.instance?.stageFile(path);
          if (to.groupId case final g?) {
            await sendGroupMedia(g, [s?.path ?? path]);
          } else {
            await shareFile(to.linkId!, s?.path ?? path, staged: s?.owned ?? false);
          }
        } else if (to.groupId case final g?) {
          await daemon.groupSend(g, t.text);
          await loadGroupMessages(g);
        } else {
          await daemon.send(to.linkId!, t.text);
        }
        return;
      } on MessageOpException {
        rethrow;
      } on Object catch (e) {
        throw MessageOpException(_reasonOf(e), e);
      }
    }
    try {
      await daemon.forwardMessage(t.chat.wire, t.id, to.wire);
      if (to.groupId case final g?) await loadGroupMessages(g);
      return;
    } on XControlException catch (e) {
      final older = e.code == XErrorCode.unknownCommand || e.code == XErrorCode.notImplemented;
      final file = t.fileId == null ? null : files[t.fileId];
      final path = file == null ? null : localFileOf(file);
      // Not on the daemon any more, or an older one: this device's own copy of a file still goes
      if ((older || e.code == XErrorCode.notFound) && path != null) {
        await _sendFile(to, path);
        return;
      }
      if (older && t.kind == MsgKind.text && t.text.isNotEmpty) {
        try {
          if (to.groupId case final g?) {
            await daemon.groupSend(g, t.text);
            await loadGroupMessages(g);
          } else {
            await daemon.send(to.linkId!, t.text);
          }
          return;
        } on Object catch (e2) {
          throw MessageOpException(_forwardReasonOf(e2), e2);
        }
      }
      throw MessageOpException(_forwardReasonOf(e), e);
    } on Object catch (e) {
      throw MessageOpException(_forwardReasonOf(e), e);
    }
  }

  Future<void> _sendFile(MsgChat to, String path) async {
    if (to.groupId case final g?) {
      await sendGroupMedia(g, [path]);
    } else {
      await shareFile(to.linkId!, path);
    }
  }

  /// The daemon's word about a message (the reply to an edit or a deletion, and the `message_changed` event).
  void onMessageChanged(MessageChanged c, {MsgChat? chat}) {
    final where = chat ?? (c.group != null ? MsgChat.group(c.group!) : (c.linkId != null ? MsgChat.link(c.linkId!) : null));
    if (where == null) return;
    if (c.hidden) {
      _hide(where, c.id);
    } else {
      _apply(where, c.id, text: c.text, editedMs: c.editedMs, deleted: c.deleted);
    }
    // A message that changed is no longer what a reply or an edit under way holds
    final q = _quotes[where.key];
    if (q != null && q.target.id == c.id && (c.deleted || c.hidden)) _quotes.remove(where.key);
    final ed = _edits[where.key];
    if (ed != null && ed.id == c.id && (c.deleted || c.hidden)) _edits.remove(where.key);
    if ((c.deleted || c.hidden) && _selected.remove(c.id) != null && _selected.isEmpty) selectionChat = null;
    safeNotify();
  }

  /// The change applied in this window; returns how to put it back.
  VoidCallback? _apply(MsgChat chat, String id, {String? text, int? editedMs, bool deleted = false}) {
    if (chat.linkId case final link?) {
      final e = chats[link]?.byId(id);
      if (e == null) return null;
      final before = (e.text, e.editedMs, e.deleted, e.reply, e.reactions, e.forwarded);
      if (deleted) {
        e
          ..deleted = true
          ..text = ''
          ..reply = null
          ..forwarded = false
          ..reactions = const [];
      } else if (text != null) {
        e
          ..text = text
          ..editedMs = editedMs ?? e.editedMs ?? 0;
      }
      return () {
        e
          ..text = before.$1
          ..editedMs = before.$2
          ..deleted = before.$3
          ..reply = before.$4
          ..reactions = before.$5
          ..forwarded = before.$6;
      };
    }
    final list = groupLines[chat.groupId];
    final i = list?.indexWhere((x) => x.id == id) ?? -1;
    if (list == null || i < 0) return null;
    final before = list[i];
    if (deleted) {
      list[i] = before.asDeleted();
    } else if (text != null) {
      list[i] = before.withEdit(text, editedMs);
    }
    return () {
      final j = list.indexWhere((x) => x.id == id);
      if (j >= 0) list[j] = before;
    };
  }

  /// The message gone from this window (deleted for this device); returns how to put it back.
  VoidCallback? _hide(MsgChat chat, String id) {
    if (chat.linkId case final link?) {
      final t = chats[link];
      final i = t?.entries.indexWhere((e) => e.id == id && e.kind != EntryKind.local) ?? -1;
      if (t == null || i < 0) return null;
      final e = t.entries.removeAt(i);
      return () {
        if (t.byId(id) == null) t.merge([e]);
      };
    }
    final list = groupLines[chat.groupId];
    final i = list?.indexWhere((x) => x.id == id) ?? -1;
    if (list == null || i < 0) return null;
    final m = list.removeAt(i);
    return () {
      if (!list.any((x) => x.id == id)) list.insert(i.clamp(0, list.length), m);
    };
  }
}
