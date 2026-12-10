// SPDX-License-Identifier: AGPL-3.0-only
// The send review (T-29): what was picked, taken, shared or pasted on the phone waits here before it goes, in every
// chat that takes photos (a person's, Support, an agent's chat, a group, Note to Self). The person sees each one,
// takes out what they do not want, crops, rotates or draws on a photo, adds more and writes a caption; Send hands the
// files to the chat's own send path in the order shown (one album, `albumMax` at most) and the caption as the text
// right after them, which every chat draws under the album (`captionFollows`, state/media.dart). The caption may be
// spoken instead of typed: a voice message recorded in the review goes right after the photos the same way and is
// drawn under them by the same rule (owner, 2026-12-04: no voice message could go with photos). No wire change: an
// older window shows the caption as the next message.
//
// Edits are made on a copy in the outgoing folder (OutgoingStaging), never on the picked file; a copy nobody sent
// (Cancel, a photo taken out, an edit replaced by another) is deleted at once.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../host/outgoing_staging.dart';
import '../host/voice_notes.dart';
import 'app_model.dart';
import 'groups.dart' show GroupSendState;
import 'long_text.dart';
import 'media.dart';
import 'threads.dart';
import 'voice.dart';

/// Where the reviewed files go.
sealed class ReviewTarget {
  const ReviewTarget();
}

/// A contact's chat: the person's or one of their agents' ([thread]); Support is a contact's chat too.
final class ChatReview extends ReviewTarget {
  const ChatReview(this.linkId, this.thread);
  final String linkId;
  final ThreadKey thread;
}

/// A group.
final class GroupReview extends ReviewTarget {
  const GroupReview(this.groupId);
  final String groupId;
}

/// Note to Self. [keepCaption]: the notes' field, which takes back a caption whose photos were not all saved.
final class NotesReview extends ReviewTarget {
  const NotesReview({this.keepCaption});
  final void Function(String caption)? keepCaption;
}

/// One file of the review: the picked file ([source], never changed) or its edited copy.
final class ReviewItem {
  ReviewItem(this.id, this.source);

  /// A local ID (keys).
  final String id;

  /// The file as it was picked, taken or shared.
  final String source;

  /// The edited copy (crop, rotation, drawing), in the outgoing folder; `null` while unedited.
  StagedFile? edited;

  /// [source] is itself a copy in the outgoing folder (a pasted picture): deleted with the review when it does not go.
  bool get ownsSource => OutgoingStaging.instance?.owns(source) ?? false;

  /// What goes: the edited copy, else the picked file.
  String get path => edited?.path ?? source;

  /// The name the contact sees.
  String get name => path.split('/').last;

  String? _typedPath;
  MediaClass _media = MediaClass.other;

  /// What it is, by its bytes (the one classifier): a photo of either kind shows as a picture and can be edited.
  MediaClass get media {
    if (_typedPath != path) {
      _media = mediaClassOfPath(path, name: name);
      _typedPath = path;
    }
    return _media;
  }

  bool get isPhoto => media.isPhoto;

  /// Bytes, when the file can be read.
  int? get size {
    try {
      return File(path).lengthSync();
    } on FileSystemException {
      return null;
    }
  }
}

/// The files of one review, the one shown, and the caption.
class SendReview extends ChangeNotifier {
  SendReview(this.target, Iterable<String> paths, {this.caption = '', this.markedUp = false}) {
    leftOut = add(paths);
  }

  /// How many of the files it opened with were left out: more than one album holds (the review says so once).
  int leftOut = 0;

  final ReviewTarget target;

  /// The files are copies marked up and signed in Quick Look (D-220): the review says the original is unchanged.
  final bool markedUp;
  final List<ReviewItem> items = [];

  /// The file shown large.
  int current = 0;

  /// The caption typed so far.
  String caption;

  /// The voice message recorded as the caption (its take's file and the take), set by the recorder's Send.
  (String, VoiceTake)? voice;

  int _seq = 0;

  /// Sent or cancelled: the review owns no copies any more.
  bool _closed = false;

  bool get closed => _closed;

  /// More files may be added: fewer than one album holds.
  bool get canAdd => items.length < albumMax;

  /// Adds [paths] after the others, up to [albumMax] in all; returns how many were left out. One left out that is a
  /// copy of ours (shared or pasted) is deleted: nothing will send it.
  int add(Iterable<String> paths) {
    var left = 0;
    for (final p in paths) {
      if (items.length >= albumMax) {
        left++;
        OutgoingStaging.instance?.release(p);
        continue;
      }
      items.add(ReviewItem('review-${++_seq}', p)..media);
    }
    notifyListeners();
    return left;
  }

  void select(int i) {
    if (i < 0 || i >= items.length || i == current) return;
    current = i;
    notifyListeners();
  }

  /// Takes [item] out (its edited copy is deleted); the one after it is shown, or the one before at the end.
  void remove(ReviewItem item) {
    final i = items.indexOf(item);
    if (i < 0) return;
    items.removeAt(i);
    _releaseAll(item);
    if (current > i || current >= items.length) current = (current - 1).clamp(0, items.length);
    notifyListeners();
  }

  /// [item] is now [copy] (an edit of what it was): the previous edited copy is deleted, the picked file stays.
  void setEdited(ReviewItem item, StagedFile copy) {
    final old = item.edited;
    item.edited = copy;
    if (old != null && old.path != copy.path) _release(old);
    notifyListeners();
  }

  /// Hands the files over for sending; from now on the send owns their copies.
  List<ReviewItem> take() {
    _closed = true;
    return List.of(items);
  }

  /// Cancel: nothing goes and every copy made here is deleted, a recorded voice message too.
  void discard() {
    if (_closed) return;
    _closed = true;
    items.forEach(_releaseAll);
    items.clear();
    if (voice case (final path, _)) VoiceFolder.instance?.discard(path);
    voice = null;
  }

  /// [item]'s copies: its edit, and its source when that is a copy of ours.
  static void _releaseAll(ReviewItem item) {
    _release(item.edited);
    if (item.ownsSource) OutgoingStaging.instance?.release(item.source);
  }

  static void _release(StagedFile? f) {
    if (f != null && f.owned) OutgoingStaging.instance?.release(f.path);
  }
}

/// The one send of a review (T-29), whatever the chat: the files in the order shown through the chat's own send path
/// (one album), then the caption as the text right after them, only once all of them went (a caption never arrives
/// without its photos). A caption that cannot go yet waits: in a contact's chat in its field (the draft), in a group
/// until the photos that failed are sent again or dismissed, in Note to Self back in its field. A [voice] caption
/// (the chats that take voice messages: a contact's and Note to Self) goes right after the photos, as the composer
/// sends a voice message after its files (T-21). Returns the first error of Note to Self, which says it; the chats
/// show their own.
Future<Object?> sendReviewed(AppModel m, ReviewTarget target, List<ReviewItem> items, String caption,
    {(String, VoiceTake)? voice}) async {
  final text = caption.trim();
  switch (target) {
    case ChatReview(:final linkId, :final thread):
      // The copies first (as the composer's attach makes them), then all at once into the chat, so nothing waits as a
      // chip in between
      final staging = OutgoingStaging.instance;
      final files = <StagedFile>[];
      for (final i in items) {
        files.add(i.edited ?? (staging == null ? StagedFile(i.source) : await staging.stageFile(i.source)));
      }
      final these = {for (final f in files) m.stageAttachment(linkId, f)};
      final sent = await m.sendStaged(linkId, these: these);
      if (text.isEmpty) {
        // The spoken caption: right after the photos, as the composer's voice message goes after its files
      } else if (!sent || m.selected?.linkId != linkId || m.openThreadOf(linkId) != thread) {
        // A photo held (its Retry, or "Approve and send" in the composer), or another chat open: the caption waits in
        // this chat's field and goes with the composer's next Send
        if (m.draftTextOf(linkId, thread).trim().isEmpty) m.setDraftText(linkId, thread, caption);
      } else if (textTooLong(caption)) {
        await m.sendTextAsFile(linkId, caption);
      } else {
        await m.send(caption);
      }
      if (voice case (final path, final take)) {
        await m.sendVoice(linkId, path, durationMs: take.durationMs, waveform: waveformOf(take.levels));
      }
      return null;
    case GroupReview(:final groupId):
      await m.sendGroupMedia(groupId, [for (final i in items) i.path], caption: text);
      // The copies the group has sent are not needed; one that failed stays for its Retry
      final waiting = {
        for (final s in m.groupSending[groupId] ?? const []) if (s.state != GroupSendState.sent) s.path,
      };
      for (final i in items) {
        if (!waiting.contains(i.path)) SendReview._releaseAll(i);
      }
      return null;
    case NotesReview(:final keepCaption):
      final failed = await m.sendNoteFiles([for (final i in items) i.path]);
      // The daemon keeps its own copy of each note
      items.forEach(SendReview._releaseAll);
      if (voice case (final path, final take)) {
        // Saved as Note to Self saves a voice message, with its length and waveform (D-218); the daemon keeps its own
        // copy, so the take goes once saved
        final lost = await m.sendNoteVoice(path, durationMs: take.durationMs, waveform: waveformOf(take.levels));
        if (failed.isEmpty && lost != null) return lost;
      }
      if (failed.isNotEmpty) {
        if (text.isNotEmpty) keepCaption?.call(caption);
        return failed.values.first;
      }
      if (text.isNotEmpty) {
        final e = await m.sendNoteText(text);
        if (e != null) {
          keepCaption?.call(caption);
          return e;
        }
      }
      return null;
  }
}
