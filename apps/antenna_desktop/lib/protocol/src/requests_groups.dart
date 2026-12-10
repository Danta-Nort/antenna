// SPDX-License-Identifier: AGPL-3.0-only
// Group conversations (x-control/8 additions, CONTROL §40; experimental): a part of requests.dart. Owner commands with
// the owner's session and no password, like `send`; no agent connection has any of them. A daemon from before groups
// answers `unknown_command`.

part of 'requests.dart';

/// Every group command (the fake daemon routes them by this type).
sealed class GroupRequest extends XRequest {
  const GroupRequest();
}

/// A new group with this node as its only member and its admin (the sequencer). [name]: 1…128 bytes.
final class GroupCreateRequest extends GroupRequest {
  const GroupCreateRequest(this.name);
  final String name;
  @override
  String get cmd => 'group_create';
  @override
  Json get fields => {'name': name};
}

/// The admin invites one of its contacts (a label or a link ID).
final class GroupInviteRequest extends GroupRequest {
  const GroupInviteRequest({required this.group, required this.contact});
  final String group;
  final String contact;
  @override
  String get cmd => 'group_invite';
  @override
  Json get fields => {'group': group, 'contact': contact};
}

/// Accept an invitation.
final class GroupAcceptRequest extends GroupRequest {
  const GroupAcceptRequest(this.group);
  final String group;
  @override
  String get cmd => 'group_accept';
  @override
  Json get fields => {'group': group};
}

/// Decline an invitation.
final class GroupDeclineRequest extends GroupRequest {
  const GroupDeclineRequest(this.group);
  final String group;
  @override
  String get cmd => 'group_decline';
  @override
  Json get fields => {'group': group};
}

/// A text to the group: 1…65,536 bytes.
final class GroupSendRequest extends GroupRequest {
  const GroupSendRequest({required this.group, required this.text, this.replyTo});
  final String group;
  final String text;

  /// x-control/9 (CONTROL §49): the group's message it answers (hex); sent only when set.
  final String? replyTo;
  @override
  String get cmd => 'group_send';
  @override
  Json get fields => {'group': group, 'text': text, 'reply_to': ?replyTo};
}

/// A photo, video or file to the group (D-172): encrypted once, the same ciphertext for every member. [original]
/// `false` says the window sent a smaller copy (the daemon never transcodes); the rest describes a photo or video as
/// `file_media` does (D-165).
final class GroupSendFileRequest extends GroupRequest {
  const GroupSendFileRequest({
    required this.group,
    required this.path,
    this.name,
    this.original = true,
    this.width,
    this.height,
    this.durationMs,
    this.posterJpeg,
  });
  final String group;
  final String path;
  final String? name;
  final bool original;
  final int? width;
  final int? height;
  final int? durationMs;
  final Uint8List? posterJpeg;
  @override
  String get cmd => 'group_send_file';
  @override
  Json get fields => {
        'group': group,
        'path': path,
        'name': ?name,
        // Absent means original: only a smaller copy says so
        if (!original) 'original': false,
        'width': ?width,
        'height': ?height,
        'duration_ms': ?durationMs,
        if (posterJpeg != null) 'poster_base64': base64.encode(posterJpeg!),
      };
}

/// The admin removes a member (a contact or a member ID).
final class GroupRemoveRequest extends GroupRequest {
  const GroupRemoveRequest({required this.group, required this.member});
  final String group;
  final String member;
  @override
  String get cmd => 'group_remove';
  @override
  Json get fields => {'group': group, 'member': member};
}

/// Leave the group: it stays as read-only history.
final class GroupLeaveRequest extends GroupRequest {
  const GroupLeaveRequest(this.group);
  final String group;
  @override
  String get cmd => 'group_leave';
  @override
  Json get fields => {'group': group};
}

/// The admin gives the group a new name (D-175): 1…128 bytes. A daemon from before it answers `unknown_command`.
final class GroupRenameRequest extends GroupRequest {
  const GroupRenameRequest({required this.group, required this.name});
  final String group;
  final String name;
  @override
  String get cmd => 'group_rename';
  @override
  Json get fields => {'group': group, 'name': name};
}

/// The admin sets the group's photo from an image file the daemon reads ([path]), or removes it ([remove]): exactly
/// one of the two (D-175). The daemon checks the file and sends only a picture rebuilt from its pixels.
final class GroupPhotoRequest extends GroupRequest {
  const GroupPhotoRequest({required this.group, this.path, this.remove = false});
  final String group;
  final String? path;
  final bool remove;
  @override
  String get cmd => 'group_photo';
  @override
  Json get fields => {'group': group, 'path': ?path, if (remove) 'remove': true};
}

/// The groups, newest first.
final class GroupListRequest extends GroupRequest {
  const GroupListRequest();
  @override
  String get cmd => 'group_list';
  @override
  Json get fields => const {};
}

/// The latest [limit] messages and system lines of a group (default 50, at most 1000), oldest first.
final class GroupMessagesRequest extends GroupRequest {
  const GroupMessagesRequest(this.group, {this.limit});
  final String group;
  final int? limit;
  @override
  String get cmd => 'group_messages';
  @override
  Json get fields => {'group': group, 'limit': ?limit};
}

/// Who has one of this node's messages in a group (addition, D-191): [id] is the message's ID or a unique prefix of 8+
/// hex characters; without it, this node's latest text or file there.
final class GroupMessageStatusRequest extends GroupRequest {
  const GroupMessageStatusRequest(this.group, {this.id});
  final String group;
  final String? id;
  @override
  String get cmd => 'group_message_status';
  @override
  Json get fields => {'group': group, 'id': ?id};
}

/// An admin makes [member] (a contact or a member ID) an admin, or takes it back (D-197). A daemon before it answers
/// `unknown_command`.
final class GroupAdminRequest extends GroupRequest {
  const GroupAdminRequest({required this.group, required this.member, required this.admin});
  final String group;
  final String member;
  final bool admin;
  @override
  String get cmd => 'group_admin';
  @override
  Json get fields => {'group': group, 'member': member, 'admin': admin};
}

/// The owner's mute and block of a group (D-197): only the fields given change. Blocking leaves the group and refuses
/// its invitations from then on.
final class GroupSetRequest extends GroupRequest {
  const GroupSetRequest(this.group, {this.muted, this.blocked});
  final String group;
  final bool? muted;
  final bool? blocked;
  @override
  String get cmd => 'group_set';
  @override
  Json get fields => {'group': group, 'muted': ?muted, 'blocked': ?blocked};
}

/// The opened group chat shows the members' messages up to [id] (D-198): the daemon tells the members what the owner
/// read. Only the opened chat sends it. Reply: `done {state}` (`told` or `nothing`).
final class GroupReadRequest extends GroupRequest {
  const GroupReadRequest({required this.group, required this.id});
  final String group;
  final String id;
  @override
  String get cmd => 'group_read';
  @override
  Json get fields => {'group': group, 'id': id};
}

/// Starts a call of the group on this node's SFU (D-210): the members' devices ring. Reply: `group_call`.
final class GroupCallStartRequest extends GroupRequest {
  const GroupCallStartRequest(this.group, {this.video = false});
  final String group;
  final bool video;
  @override
  String get cmd => 'group_call_start';
  @override
  Json get fields => {'group': group, if (video) 'video': true};
}

/// Joins a running call of the group (D-210). Reply: `group_call`.
final class GroupCallJoinRequest extends GroupRequest {
  const GroupCallJoinRequest({required this.group, required this.call});
  final String group;
  final String call;
  @override
  String get cmd => 'group_call_join';
  @override
  Json get fields => {'group': group, 'call': call};
}

/// Leaves a call of the group (D-210). Reply: `done {state: "left"}`.
final class GroupCallLeaveRequest extends GroupRequest {
  const GroupCallLeaveRequest({required this.group, required this.call});
  final String group;
  final String call;
  @override
  String get cmd => 'group_call_leave';
  @override
  Json get fields => {'group': group, 'call': call};
}

/// The group's calls of the last 3 hours (D-210). Reply: `group_calls`.
final class GroupCallsRequest extends GroupRequest {
  const GroupCallsRequest(this.group);
  final String group;
  @override
  String get cmd => 'group_calls';
  @override
  Json get fields => {'group': group};
}

/// Whether this node has an SFU for group calls (D-210): `group_call_sfu` with nothing set. Reply: `group_call_sfu
/// {sfu}`; never the URL, key or secret.
final class GroupCallSfuStatusRequest extends GroupRequest {
  const GroupCallSfuStatusRequest();
  @override
  String get cmd => 'group_call_sfu';
  @override
  Json get fields => const {};
}

/// Sets this node's SFU for group calls (D-210): its `wss://` URL, API key and secret, all three together; the secret
/// goes into the node's store and never comes back. Reply: `group_call_sfu {sfu}`.
final class GroupCallSfuRequest extends GroupRequest {
  const GroupCallSfuRequest({required this.url, required this.key, required this.secret});
  final String url;
  final String key;
  final String secret;
  @override
  String get cmd => 'group_call_sfu';
  @override
  Json get fields => {'url': url, 'key': key, 'secret': secret};

  // The secret never reaches a log.
  @override
  String toString() => 'GroupCallSfuRequest($url)';
}
