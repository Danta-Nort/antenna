// SPDX-License-Identifier: AGPL-3.0-only
// What a tap on a file does, the one path for every place a file is drawn (D-220): a chat's row of a person, a group,
// Support or an agent, Note to Self, the Files and Media pages. On a phone a file that is not a photo or a video opens
// in Antenna's own Quick Look over the app, as WhatsApp and iMessage open a document: only the copy the gate lets
// through (`state/file_open.dart`: the daemon's saved and checked copy, or the owner's own), never anything still on
// its way, being checked, waiting, held or flagged. Quick Look runs in iOS's sandbox; the app never parses the file.
// Where Quick Look cannot show the type, the share sheet's "Open in…". A file the gate holds opens at most the
// daemon's safe preview (its own words about the file, never the file).
//
// A PDF (or a picture) can be marked up and signed there with Apple's Markup on a copy: when the person taps Done, the
// copy comes back, the viewer closes and the copy goes into the same chat's send review (T-29), as iMessage puts a
// marked-up attachment into its message field. From there it is any picked file: the same Send, policy and secret
// scan; ✕ deletes it. The original is never changed.
//
// Photos and videos keep their viewer and player (chat_media.dart, chat_video.dart); a computer opens a file with its
// app or shows the safe preview, as before.

import 'package:flutter/material.dart';

import '../../host/media_show.dart';
import '../../host/outgoing_staging.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/file_open.dart';
import '../../state/media.dart';
import '../../state/message_ops.dart';
import '../../state/send_review.dart';
import '../app_scope.dart';
import '../chat/message_menu.dart' show MessageMenuScope;
import '../chat/message_targets.dart' show forwardTargetOfFile;
import '../send/send_review.dart' show openSendReview;
import 'file_menu.dart';
import 'image_thumbnail.dart';

/// The copy of [f] Quick Look may get here, or `null` when the gate holds it (`quickLookGateOf`).
String? quickLookPathOf(AppModel m, FileInfo f) {
  final local = m.localFileOf(f);
  final c = m.contactById(f.linkId);
  final gate = quickLookGateOf(f, level: c?.trust ?? 0, closeness: c?.closeness, saved: local != null);
  return gate == QuickLookGate.open ? local : null;
}

/// The chat a marked-up copy of [f] goes back to: the chat it is shown in, else the chat it came in; `null` where no
/// file can be sent (a message request).
ReviewTarget? reviewTargetOfFile(BuildContext context, AppModel m, FileInfo f) {
  final chat = MessageMenuScope.maybeOf(context)?.target.chat ?? forwardTargetOfFile(m, f)?.chat;
  if (chat == null) return null;
  return reviewTargetOfChat(m, chat);
}

/// [chat] as the send review's target; `null` for a link this window has no contact for.
ReviewTarget? reviewTargetOfChat(AppModel m, MsgChat chat) {
  if (chat.isNotes) return const NotesReview();
  if (chat.groupId case final g?) return GroupReview(g);
  final link = chat.linkId;
  if (link == null || m.contactById(link) == null) return null;
  return ChatReview(link, m.openThreadOf(link));
}

/// A tap on file [f], wherever it is drawn.
Future<void> openFile(BuildContext context, FileInfo f) async {
  final m = AppScope.read(context);
  if (m.phone && !isMediaClass(mediaClassOf(f)) && MediaShow.instance != null) {
    final path = quickLookPathOf(m, f);
    if (path != null) {
      return quickLook(context, path, name: f.name, sendTo: reviewTargetOfFile(context, m, f));
    }
    // Held by the gate: at most the daemon's safe preview, never the file
    if (fileActionsOf(m, f).contains(FileAction.preview)) await runFileAction(context, f, FileAction.preview);
    return;
  }
  final actions = fileActionsOf(m, f);
  for (final a in [FileAction.open, FileAction.preview]) {
    if (actions.contains(a)) return runFileAction(context, f, a);
  }
  if (showsThumbnail(m, f) && imagePreviewReady(f)) {
    await showImageViewer(context, [viewerImageOf(f)], initialIndex: 0);
  }
}

/// A tap on a note's file [f] (Note to Self): the owner's own file, opened from the daemon's copy once it is saved here
/// (never while it arrives from another own device or is held), the same Quick Look, and a marked-up copy goes back
/// into Note to Self. A computer opens it with its app.
Future<void> openNoteFile(BuildContext context, NoteFileInfo f) async {
  final path = f.saved ? f.path : null;
  if (path == null) return;
  final m = AppScope.read(context);
  if (m.phone && MediaShow.instance != null) {
    if (isMediaClass(mediaClassOfTyped(f.mime, f.name))) return;
    return quickLook(context, path, name: f.name, sendTo: const NotesReview());
  }
  await m.openLocalFile(path);
}

/// A photo or a video: their own viewer and player, never Quick Look from here.
bool isMediaClass(MediaClass c) => c.isPhoto || c == MediaClass.video;

/// Quick Look over [path], a copy the gate let through (or a note's own file); [name]: what a marked-up copy is called
/// when it is sent; [sendTo]: the chat a marked-up copy goes to (`null`: no Markup). The share sheet where Quick Look
/// cannot show the type.
Future<void> quickLook(BuildContext context, String path, {required String name, ReviewTarget? sendTo}) async {
  final show = MediaShow.instance;
  if (show == null) return;
  final out = await show.preview(path, edit: sendTo != null);
  if (!out.shown) {
    try {
      await show.share(path);
    } on MediaShowException {
      // No sheet either: nothing more to offer
    }
    return;
  }
  final copy = out.editedCopy;
  if (copy == null) return;
  // Ours from now on: into the outgoing folder (a copy the review deletes on ✕), the native side's folder emptied
  final staged = sendTo == null ? null : OutgoingStaging.instance?.adopt(copy, name: name);
  await show.discard(copy);
  if (staged == null) return;
  if (!context.mounted) {
    OutgoingStaging.instance?.release(staged);
    return;
  }
  await openSendReview(context, sendTo!, [staged], markedUp: true);
}
