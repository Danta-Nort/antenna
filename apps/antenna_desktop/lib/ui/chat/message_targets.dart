// SPDX-License-Identifier: AGPL-3.0-only
// The one way a message on screen becomes a [MessageTarget] for its actions (T-30): a chat's entry, a group's
// message, and a photo of an album in either. What a file is comes from the one classifier (state/media.dart), so a
// photo, a voice message and a document get the same actions in every chat.

import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/media.dart';
import '../../state/message_actions.dart';
import '../../state/message_ops.dart';
import '../../state/support_contact.dart';
import '../../state/voice.dart';

/// What [f] is as a message.
MsgKind kindOfFile(FileInfo f, {bool album = false}) {
  if (isVoiceNote(f)) return MsgKind.voice;
  final c = mediaClassOf(f);
  if (c.isPhoto) return album ? MsgKind.album : MsgKind.photo;
  if (c == MediaClass.video) return album ? MsgKind.album : MsgKind.video;
  return MsgKind.file;
}

/// The chat kind of contact [c]: Support, an agent, or a person.
ChatKind chatKindOfContact(ContactInfo? c) =>
    c == null ? ChatKind.direct : chatKindOf(support: isSupportContact(c), agent: c.peerKind == 'agent');

/// Entry [e] of contact [linkId]'s chat. [file]: its file record, when it is a file; [album]: a photo of an album.
MessageTarget targetOfEntry(AppModel m, String linkId, ChatEntry e, {FileInfo? file, bool album = false}) {
  final f = file ?? m.fileByMessage(e.id);
  final kind = e.deleted
      ? MsgKind.deleted
      : f != null
          ? kindOfFile(f, album: album)
          : (e.isFile ? MsgKind.file : MsgKind.text);
  return MessageTarget(
    chat: MsgChat.link(linkId),
    id: e.id,
    kind: kind,
    chatKind: chatKindOfContact(m.contactById(linkId)),
    mine: e.outgoing,
    byMyAgent: e.outgoing && e.viaAgent != null,
    sentAt: e.at,
    text: kind == MsgKind.text ? e.text : '',
    onDaemon: e.seq != null,
    fileId: f?.id,
  );
}

/// The entry of [linkId]'s chat behind file [f] (a photo of an album, a voice message), as a target.
MessageTarget? targetOfFile(AppModel m, FileInfo f, {bool album = false}) {
  final id = f.messageId;
  if (id == null) return null;
  final e = m.chats[f.linkId]?.byId(id);
  if (e != null) return targetOfEntry(m, f.linkId, e, file: f, album: album);
  return null;
}

/// The message behind file [f] wherever it is, for Forward from a file's own menu and the photo viewer (D-216): its chat
/// entry, its group message, or, when neither is on screen, the message the daemon names for it in the contact's chat.
/// `null` for a file with no message (one still being sent).
MessageTarget? forwardTargetOfFile(AppModel m, FileInfo f) {
  final shown = targetOfFile(m, f);
  if (shown != null) return shown;
  for (final g in m.groupLines.entries) {
    final x = g.value.where((x) => x.file?.id == f.id).firstOrNull;
    if (x != null) return targetOfGroupMessage(m, g.key, x);
  }
  final id = f.messageId;
  if (id == null) return null;
  return MessageTarget(
    chat: MsgChat.link(f.linkId),
    id: id,
    kind: kindOfFile(f),
    chatKind: chatKindOfContact(m.contactById(f.linkId)),
    mine: !f.incoming,
    sentAt: DateTime.fromMillisecondsSinceEpoch(f.createdMs),
    fileId: f.id,
  );
}

/// Message [x] of group [groupId]. [album]: a photo of an album.
MessageTarget targetOfGroupMessage(AppModel m, String groupId, GroupMessage x, {bool album = false}) {
  final f = x.file == null ? null : m.files[x.file!.id];
  final kind = x.deleted
      ? MsgKind.deleted
      : x.kind == 'file'
          ? (f != null ? kindOfFile(f, album: album) : _kindOfRef(x, album: album))
          : MsgKind.text;
  return MessageTarget(
    chat: MsgChat.group(groupId),
    id: x.id,
    kind: kind,
    chatKind: ChatKind.group,
    mine: x.own,
    sentAt: x.at,
    text: kind == MsgKind.text ? (x.text ?? '') : '',
    fileId: x.file?.id,
    author: x.author,
    contact: x.contact,
  );
}

/// A group file whose record has not come yet: by the sender's type.
MsgKind _kindOfRef(GroupMessage x, {required bool album}) {
  final c = mediaClassOfTyped(x.file?.senderMime ?? '', x.fileName ?? '');
  if (c.isPhoto || c == MediaClass.video) return album ? MsgKind.album : (c.isPhoto ? MsgKind.photo : MsgKind.video);
  return MsgKind.file;
}
