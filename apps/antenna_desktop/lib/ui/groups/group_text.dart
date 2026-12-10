// SPDX-License-Identifier: AGPL-3.0-only
// The words of a group: who someone is in it, its system lines, its row's preview, the member count.

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/file_title.dart';
import '../../state/media.dart';

/// A member's name as this node can give it: "you", the contact's name, or "a member" for someone this node has no
/// link with (their name is not known here: the group carries no names, GROUPS.md §2.2).
String groupMemberName(AppLocalizations l, {required bool you, String? contact}) =>
    you ? l.groupYou : (contact ?? l.groupSomeone);

/// A system line in words; `null` for a change this window does not know (from a newer daemon), which is not shown.
String? groupLineText(AppLocalizations l, GroupLine e) {
  final who = e.contact ?? l.groupSomeone;
  final by = e.byContact ?? l.groupSomeone;
  return switch (e.change) {
    'created' => e.you ? l.groupLineCreatedYou : l.groupLineCreated(who),
    'added' when e.byYou => l.groupLineAddedByYou(who),
    'added' => e.you ? l.groupLineAddedYou(by) : l.groupLineAdded(by, who),
    'joined' => e.by == null ? l.groupLineJoinedYou : l.groupLineAddedYou(by),
    'removed' when e.you => l.groupLineRemovedYou(by),
    'removed' when e.byYou => l.groupLineRemovedByYou(who),
    'removed' => l.groupLineRemoved(by, who),
    'left' => e.you ? l.groupLineLeftYou : l.groupLineLeft(who),
    // The admin's changes (D-175): the member is who made them
    'renamed' => e.you ? l.groupLineRenamedYou(e.name ?? '') : l.groupLineRenamed(who, e.name ?? ''),
    'photo' => e.you ? l.groupLinePhotoYou : l.groupLinePhoto(who),
    'photo_removed' => e.you ? l.groupLinePhotoRemovedYou : l.groupLinePhotoRemoved(who),
    // Several admins (D-197): the member whose role changed, by an admin
    'admin_added' when e.you => l.groupLineAdminAddedYou(by),
    'admin_added' when e.byYou => l.groupLineAdminAddedByYou(who),
    'admin_added' => l.groupLineAdminAdded(by, who),
    'admin_removed' when e.you => l.groupLineAdminRemovedYou(by),
    'admin_removed' when e.byYou => l.groupLineAdminRemovedByYou(who),
    'admin_removed' => l.groupLineAdminRemoved(by, who),
    // A contact's word that it is a member did not hold (D-224): the contact is who it was
    'contact_mismatch' => l.groupLineContactMismatch(who),
    // A contact's invitation claimed this group's ID; it was never opened (GROUPS.md §6)
    'invite_conflict' => l.groupLineInviteConflict(who),
    _ => null,
  };
}

/// What a file message is, in one word or the file's name.
String groupFileWord(AppLocalizations l, GroupMessage m) {
  final f = m.file;
  final c = f == null ? null : mediaClassOfTyped(f.senderMime, m.fileName ?? '');
  if (c != null && c.isPhoto) return l.groupPreviewPhoto;
  if (c == MediaClass.video) return l.groupPreviewVideo;
  return l.listPreviewFile(fileTitle(m.fileName ?? ''));
}

/// A group's row preview: the latest message with its author, or the latest system line.
String groupPreview(AppLocalizations l, GroupMessage? m) {
  if (m == null) return '';
  if (m.kind == 'event') {
    final line = m.line;
    return line == null ? '' : (groupLineText(l, line) ?? '');
  }
  final what = m.kind == 'file' ? groupFileWord(l, m) : (m.text ?? '').replaceAll('\n', ' ');
  if (m.own) return l.listPreviewYou(what);
  return l.groupPreviewAuthor(m.contact ?? l.groupSomeone, what);
}

/// Why an invitation did not go, in words.
String groupInviteError(AppLocalizations l, XControlException e) => switch (e.code) {
      XErrorCode.network => l.groupInviteOffline,
      XErrorCode.badRequest => l.groupInviteOldApp,
      _ => e.message,
    };

/// A group that cannot be written to: what it is waiting for, in words.
String groupStateWords(AppLocalizations l, GroupInfo g) => switch (g.status) {
      GroupStatus.invited => l.groupInvitedBy(g.invitedBy ?? l.groupSomeone),
      GroupStatus.joining => l.groupJoining,
      _ => l.groupLeftNote,
    };
