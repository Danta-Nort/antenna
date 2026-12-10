// SPDX-License-Identifier: AGPL-3.0-only
// What a message is in a few words, one source for every place that says it: the chat list's row (T-25) and the
// phone's notifications (the core's notice `kind`, crates/antenna-core/src/extension.rs; Android here, iOS in the
// extension's Localizable.strings, which carry the same words and are checked against these by
// test/unit/message_words_test.dart).

import '../l10n/app_localizations.dart';
import '../state/camera_media.dart' show durationLabel;
import '../state/file_title.dart';
import '../state/media.dart';

/// The words for a message of [kind] as the chat list's row says them: `photo`, `video`, `voice` and `video_note` (a
/// video message, D-213; both with their length when known), `file` (by its [name]'s title, without the extension:
/// D-220); `null` for a kind that has no words of its own (a text says itself).
String? kindWords(AppLocalizations l, String? kind, {String? name, int? durationMs}) => switch (kind) {
      'photo' => l.notifyPhoto,
      'video' => l.notifyVideo,
      'voice' => (durationMs ?? 0) > 0 ? '${l.composerVoice} ${durationLabel(durationMs!)}' : l.composerVoice,
      'video_note' =>
        (durationMs ?? 0) > 0 ? '${l.composerVideoNote} ${durationLabel(durationMs!)}' : l.composerVideoNote,
      'file' => name == null || fileTitle(name).isEmpty ? l.notifyFile : l.listPreviewFile(fileTitle(name)),
      'request' => l.notifyFileRequest,
      'message_request' => l.notifyMessageRequest,
      _ => null,
    };

/// The kind of a file by its type, as the core decides it for a notification (`Glance::of_file`): the voice type is a
/// voice message, any picture a photo, any video a video, everything else a file.
String fileKind(String mime, {String voiceMime = 'audio/mp4'}) {
  if (mime == voiceMime) return 'voice';
  return _kindOf(mediaClassOfMime(mime));
}

/// The kind of a file told by its [name] alone (a history line has no type): the voice recorder's `.m4a`, the camera's
/// and the usual pictures, the usual videos, else a file.
String fileKindByName(String name) {
  final c = mediaClassOfName(name);
  if (isVideoNoteTyped(c, name)) return 'video_note';
  // The voice recorder's files are `.m4a`; other audio is a file
  if (c == MediaClass.audio && name.toLowerCase().endsWith('.m4a')) return 'voice';
  return _kindOf(c);
}

/// A notice's kind for a media class from the one classifier (state/media.dart): any photo a photo, any video a video.
String _kindOf(MediaClass? c) => switch (c) {
      final c? when c.isPhoto => 'photo',
      MediaClass.video => 'video',
      _ => 'file',
    };

/// A notification's body for a notice of the core: the text, or the kind's words with a capital first letter (the
/// row's "file plan.pdf" is "File plan.pdf" alone).
/// [who]: the person's name when the notice may name them (a wake, an SOS and an "I'm OK" say who).
/// [videoNote]: a `video` the core marked a video message (D-213).
String noticeBody(AppLocalizations l,
    {String? kind, String? text, String? name, int? durationMs, String? who, bool videoNote = false}) {
  final named = who != null && who.isNotEmpty;
  if (kind == 'video' && videoNote) kind = 'video_note';
  switch (kind) {
    case 'text':
      return text ?? l.notifyNewMessage;
    case 'wake' when named:
      return l.ringTitleWake(who);
    case 'sos' when named:
      return l.ringTitleSos(who);
    case 'ok':
      return named ? l.wakeLineOkIn(who) : l.notifyOkAny;
    case 'call':
      return l.callIncomingVoice;
    case 'missed_call':
      return l.callMissed;
  }
  final w = kindWords(l, kind, name: name, durationMs: durationMs);
  if (w == null || w.isEmpty) return l.notifyNewMessage;
  return w[0].toUpperCase() + w.substring(1);
}

/// A notification's title: who, in which chat ("Anna", "Anna in Family", "Family", "Anna · Helper"); [fallback] when
/// the core may not name anyone.
String noticeTitle(AppLocalizations l, {String? title, String? group, String? agent, required String fallback}) {
  final name = title ?? '';
  if (group != null && group.isNotEmpty) return name.isEmpty ? group : l.notifyInGroup(name, group);
  if (name.isEmpty) return fallback;
  if (agent != null && agent.isNotEmpty) return l.chatAgentTitle(name, agent);
  return name;
}
