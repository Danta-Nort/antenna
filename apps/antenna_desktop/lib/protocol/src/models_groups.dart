// SPDX-License-Identifier: AGPL-3.0-only
// Group conversations (x-control/8 additions, CONTROL §40, PROTOCOL §28; experimental): a part of models.dart. Names,
// texts and file names are contact data. A group file on a member's node is also an ordinary received file (`files`,
// the `file` event) with the same ID, kept under [GroupFileRef.linkId].

part of 'models.dart';

/// Where a group stands on this node.
abstract final class GroupStatus {
  static const invited = 'invited';
  static const joining = 'joining';
  static const member = 'member';
  static const left = 'left';
  static const declined = 'declined';
}

/// A member as this node knows it.
final class GroupMember {
  const GroupMember({
    required this.memberId,
    this.contact,
    this.linkId,
    this.you = false,
    this.sequencer = false,
    bool? admin,
    bool? creator,
  })  : admin = admin ?? sequencer,
        creator = creator ?? sequencer;

  factory GroupMember.fromJson(Json j) {
    final sequencer = _bool(j, 'sequencer');
    // A daemon before D-197 has one admin, the sequencer, who also made the group
    final known = j.containsKey('admin') || j.containsKey('creator');
    return GroupMember(
      memberId: _str(j, 'member_id'),
      contact: _optStr(j, 'contact'),
      linkId: _optStr(j, 'link_id'),
      you: _bool(j, 'you'),
      sequencer: sequencer,
      admin: known ? _bool(j, 'admin') || _bool(j, 'creator') : sequencer,
      creator: known ? _bool(j, 'creator') : sequencer,
    );
  }

  /// 32 random bytes per node per group (hex), not linked to any link key.
  final String memberId;

  /// The contact this node has a link with for that member; `null`: a member this node has no link with.
  final String? contact;

  /// That contact's link (hex); a daemon before this addition gives none.
  final String? linkId;
  final bool you;

  /// Orders membership changes (D-154): only it adds members.
  final bool sequencer;

  /// An admin (D-197): renames the group, changes its photo, makes and unmakes admins, removes members.
  final bool admin;

  /// Made the group; always an admin.
  final bool creator;
}

/// A group.
final class GroupInfo {
  const GroupInfo({
    required this.groupId,
    required this.name,
    required this.status,
    this.invitedBy,
    this.epoch = 0,
    this.sequencer = false,
    this.members = const [],
    this.held = 0,
    this.photo,
    this.waiting = 0,
    bool? admin,
    this.muted = false,
    this.blocked = false,
    this.alsoInvitedBy = const [],
    this.byLink = false,
    this.invitedMembers = 0,
  }) : admin = admin ?? sequencer;

  factory GroupInfo.fromJson(Json j) => GroupInfo(
        groupId: _str(j, 'group_id'),
        name: _str(j, 'name'),
        status: _str(j, 'status'),
        invitedBy: _optStr(j, 'invited_by'),
        epoch: _optInt(j, 'epoch') ?? 0,
        sequencer: _bool(j, 'sequencer'),
        members: [for (final m in _list(j, 'members')) GroupMember.fromJson(m)],
        held: _optInt(j, 'held') ?? 0,
        photo: _optStr(j, 'photo'),
        waiting: _optInt(j, 'waiting') ?? 0,
        // A daemon before D-197: the sequencer is the only admin
        admin: j.containsKey('admin') ? _bool(j, 'admin') : _bool(j, 'sequencer'),
        muted: _bool(j, 'muted'),
        blocked: _bool(j, 'blocked'),
        alsoInvitedBy: _strList(j, 'also_invited_by'),
        byLink: _bool(j, 'by_link'),
        invitedMembers: _optInt(j, 'invited_members') ?? 0,
      );

  final String groupId;

  /// From the inviter for a group this node joined: contact data.
  final String name;

  /// [GroupStatus].
  final String status;

  /// The contact who invited this node (an invitation).
  final String? invitedBy;
  final int epoch;

  /// This node orders membership changes (adds and removes).
  final bool sequencer;

  /// Members of the current epoch (empty before joining and after leaving).
  final List<GroupMember> members;

  /// Frames that wait for an earlier one.
  final int held;

  /// The group's photo for `picture_photo` (D-175): the picture this node rebuilt after its check; `null` while there
  /// is none or it was not shown.
  final String? photo;

  /// This node's messages not yet with every member (D-177), some of them in the members' mailboxes.
  final int waiting;

  /// This node is an admin of the group (D-197).
  final bool admin;

  /// The owner muted the group's notifications (kept by the daemon for every window and the phone).
  final bool muted;

  /// The owner blocked the group: this node is out of it and refuses its invitations.
  final bool blocked;

  /// Other contacts whose invitations claimed this group's ID (GROUPS.md §6): never opened; for an invitation, the
  /// owner sees them before joining.
  final List<String> alsoInvitedBy;

  /// A pending invitation that came as the group of a link the owner opened (D-197 as amended 2026-12-07): the window
  /// asks "Join group X?" at once. It never joins by itself. `false` from a daemon before the addition.
  final bool byLink;

  /// The member count a pending invitation states (the inviter's word); 0 when the daemon does not say.
  final int invitedMembers;

  /// The same group with the owner's mute or block changed (the window's view until the daemon's reply).
  GroupInfo withFlags({bool? muted, bool? blocked}) => GroupInfo(
        groupId: groupId,
        name: name,
        status: status,
        invitedBy: invitedBy,
        epoch: epoch,
        sequencer: sequencer,
        members: members,
        held: held,
        photo: photo,
        waiting: waiting,
        admin: admin,
        muted: muted ?? this.muted,
        blocked: blocked ?? this.blocked,
        alsoInvitedBy: alsoInvitedBy,
        byLink: byLink,
        invitedMembers: invitedMembers,
      );

  bool get isMember => status == GroupStatus.member;
  bool get isInvited => status == GroupStatus.invited;
  bool get hasLeft => status == GroupStatus.left;
}

/// A file in a group message.
final class GroupFileRef {
  const GroupFileRef({
    required this.id,
    required this.size,
    required this.senderMime,
    this.original = true,
    this.width,
    this.height,
    this.durationMs,
    this.linkId,
  });

  factory GroupFileRef.fromJson(Json j) => GroupFileRef(
        id: _str(j, 'id'),
        size: _int(j, 'size'),
        senderMime: _optStr(j, 'sender_mime') ?? '',
        original: _bool(j, 'original', fallback: true),
        width: _optInt(j, 'width'),
        height: _optInt(j, 'height'),
        durationMs: _optInt(j, 'duration_ms'),
        linkId: _optStr(j, 'link_id'),
      );

  /// The file's ID, as in `files`.
  final String id;
  final int size;

  /// The type the sender's check found (the receiver's own check decides).
  final String senderMime;

  /// The sender kept the original bytes (D-159).
  final bool original;
  final int? width;
  final int? height;
  final int? durationMs;

  /// The link whose file record holds it here (the author's); `null` for this node's own file, and for a file this
  /// node does not receive ([GroupMessage.fileNotReceived]).
  final String? linkId;

}

/// A system line (addition): what happened to the group's membership, as this node saw it.
final class GroupLine {
  const GroupLine({
    required this.change,
    required this.member,
    this.contact,
    this.linkId,
    this.you = false,
    this.by,
    this.byContact,
    this.byYou = false,
    this.name,
  });

  factory GroupLine.fromJson(Json j) => GroupLine(
        change: _str(j, 'change'),
        member: _str(j, 'member'),
        contact: _optStr(j, 'contact'),
        linkId: _optStr(j, 'link_id'),
        you: _bool(j, 'you'),
        by: _optStr(j, 'by'),
        byContact: _optStr(j, 'by_contact'),
        byYou: _bool(j, 'by_you'),
        name: _optStr(j, 'name'),
      );

  /// `created`, `added`, `joined`, `removed`, `left`, `renamed`, `photo`, `photo_removed` (the member is the admin who
  /// did it, D-175), `admin_added`, `admin_removed` (the member whose role changed, `by` the admin, D-197),
  /// `contact_mismatch` (the contact whose word that it is a member did not hold, D-224), `invite_conflict` (the
  /// contact who sent an invitation claiming this group's ID, never opened); the vocabulary may grow.
  final String change;
  final String member;
  final String? contact;
  final String? linkId;
  final bool you;
  final String? by;
  final String? byContact;
  final bool byYou;

  /// The new name, for `renamed`: contact data.
  final String? name;
}

/// A group message, or a system line ([kind] `event`).
final class GroupMessage {
  const GroupMessage({
    required this.id,
    required this.author,
    this.contact,
    this.linkId,
    this.own = false,
    required this.ts,
    required this.kind,
    this.text,
    this.fileName,
    this.file,
    this.line,
    this.delivery,
    this.reply,
    this.forwarded = false,
    this.editedMs,
    this.deleted = false,
  });

  factory GroupMessage.fromJson(Json j) => GroupMessage(
        id: _str(j, 'id'),
        author: _str(j, 'author'),
        contact: _optStr(j, 'contact'),
        linkId: _optStr(j, 'link_id'),
        own: _bool(j, 'own'),
        ts: _optInt(j, 'ts') ?? 0,
        kind: _str(j, 'kind'),
        text: _optStr(j, 'text'),
        fileName: _optStr(j, 'file_name'),
        file: j['file'] is Map<String, Object?> ? GroupFileRef.fromJson(_obj(j, 'file')) : null,
        line: j['event'] is Map<String, Object?> ? GroupLine.fromJson(_obj(j, 'event')) : null,
        delivery: j['delivery'] is Map<String, Object?> ? GroupDelivery.fromJson(_obj(j, 'delivery')) : null,
        reply: ReplyView.parse(j['reply']),
        forwarded: _bool(j, 'forwarded'),
        editedMs: _optInt(j, 'edited_ms'),
        deleted: _bool(j, 'deleted'),
      );

  final String id;

  /// The author's member ID (hex); for a line, the member it happened to.
  final String author;

  /// The contact this node has a link with for the author.
  final String? contact;

  /// That contact's link (hex), for its picture.
  final String? linkId;
  final bool own;

  /// The author's clock, ms (this node's for a line).
  final int ts;

  /// `text`, `file`, `event`; anything else is from a newer daemon and is not shown.
  final String kind;
  final String? text;
  final String? fileName;
  final GroupFileRef? file;
  final GroupLine? line;

  /// For the owner's own text or file: how many of the members it went to have it (addition, D-191); `null` from a
  /// daemon before it, for someone else's message, or when it went to nobody.
  final GroupDelivery? delivery;

  /// x-control/9 (CONTROL §49, D-215): the message this one answers.
  final ReplyView? reply;

  /// Forwarded from another chat (never who wrote the original).
  final bool forwarded;

  /// When it was last edited ([text] is the newest version); `null`: never.
  final int? editedMs;

  /// Deleted for everyone by its author: no text and no file.
  final bool deleted;

  DateTime get at => DateTime.fromMillisecondsSinceEpoch(ts);

  /// Someone else's file this node does not receive: its author is not the owner's contact, and a stranger's level
  /// takes no files (D-224), so the daemon keeps no record of it ([GroupFileRef.linkId] absent).
  bool get fileNotReceived => kind == 'file' && !own && !deleted && file != null && file!.linkId == null;

  /// The same message with a new [delivery].
  GroupMessage withDelivery(GroupDelivery? d) => _copy(delivery: d);

  /// The same message edited to [newText] at [at] (ms).
  GroupMessage withEdit(String newText, int? at) => _copy(text: newText, editedMs: at ?? editedMs ?? 0);

  /// The same message deleted for everyone: its text and file are gone.
  GroupMessage asDeleted() => _copy(deleted: true, clearContent: true);

  GroupMessage _copy({GroupDelivery? delivery, String? text, int? editedMs, bool? deleted, bool clearContent = false}) =>
      GroupMessage(
        id: id,
        author: author,
        contact: contact,
        linkId: linkId,
        own: own,
        ts: ts,
        kind: kind,
        text: clearContent ? null : (text ?? this.text),
        fileName: clearContent ? null : fileName,
        file: clearContent ? null : file,
        line: line,
        delivery: delivery ?? this.delivery,
        reply: clearContent ? null : reply,
        forwarded: !clearContent && forwarded,
        editedMs: clearContent ? null : (editedMs ?? this.editedMs),
        deleted: deleted ?? this.deleted,
      );
}

/// How many of the members one of the owner's messages went to have it (addition, D-191).
final class GroupDelivery {
  const GroupDelivery({required this.id, required this.deliveredTo, required this.recipients, this.readBy = 0});

  factory GroupDelivery.fromJson(Json j) => GroupDelivery(
        id: _optStr(j, 'id') ?? '',
        deliveredTo: _optInt(j, 'delivered_to') ?? 0,
        recipients: _optInt(j, 'recipients') ?? 0,
        readBy: _optInt(j, 'read_by') ?? 0,
      );

  /// The message.
  final String id;
  final int deliveredTo;
  final int recipients;

  /// How many of them read it (D-198; 0 from a daemon before it).
  final int readBy;

  bool get all => recipients > 0 && deliveredTo >= recipients;
  bool get readByAll => recipients > 0 && readBy >= recipients;
}

/// Where one member stands with one of the owner's messages (addition, D-191).
abstract final class GroupMark {
  /// The member's own node has it.
  static const delivered = 'delivered';

  /// The admin has it and passes it on: this node has no link with the member.
  static const withAdmin = 'with_admin';

  /// On its way.
  static const sending = 'sending';

  /// The member read it (D-198); it is delivered too.
  static const read = 'read';
}

/// One member of `group_message_status`.
final class GroupRecipient {
  const GroupRecipient({
    required this.memberId,
    this.contact,
    this.linkId,
    required this.state,
    this.at,
    this.sequencer = false,
    this.readAt,
  });

  factory GroupRecipient.fromJson(Json j) => GroupRecipient(
        memberId: _str(j, 'member_id'),
        contact: _optStr(j, 'contact'),
        linkId: _optStr(j, 'link_id'),
        state: _optStr(j, 'state') ?? GroupMark.sending,
        at: _optInt(j, 'at'),
        sequencer: _bool(j, 'sequencer'),
        readAt: _optInt(j, 'read_at'),
      );

  final String memberId;

  /// The contact this node has a link with for that member; `null`: a member with no link here.
  final String? contact;
  final String? linkId;

  /// [GroupMark]; anything else is from a newer daemon and reads as on its way.
  final String state;

  /// When this node learned it was delivered (its own clock, ms).
  final int? at;

  /// The admin.
  final bool sequencer;

  /// When this node learned the member read it (its own clock, ms; D-198).
  final int? readAt;

  bool get isRead => state == GroupMark.read || readAt != null;
}

/// `group_message_status` (addition, D-191): the members the message went to who are still in the group.
final class GroupMessageStatusReply extends Reply {
  const GroupMessageStatusReply(
      {required this.groupId,
      required this.id,
      required this.deliveredTo,
      required this.recipients,
      this.members = const [],
      this.readBy = 0});

  factory GroupMessageStatusReply.fromJson(Json j) => GroupMessageStatusReply(
        groupId: _str(j, 'group_id'),
        id: _str(j, 'id'),
        deliveredTo: _optInt(j, 'delivered_to') ?? 0,
        recipients: _optInt(j, 'recipients') ?? 0,
        members: [for (final m in _list(j, 'members')) GroupRecipient.fromJson(m)],
        readBy: _optInt(j, 'read_by') ?? 0,
      );

  final String groupId;
  final String id;
  final int deliveredTo;
  final int recipients;
  final List<GroupRecipient> members;

  /// How many of them read it (D-198).
  final int readBy;
}

/// `group`: one group after a command.
final class GroupReply extends Reply {
  const GroupReply(this.group);
  final GroupInfo group;
}

/// `groups`: newest first.
final class GroupsReply extends Reply {
  const GroupsReply(this.groups);
  final List<GroupInfo> groups;
}

/// `group_messages`: oldest first.
final class GroupMessagesReply extends Reply {
  const GroupMessagesReply({required this.groupId, required this.messages});

  factory GroupMessagesReply.fromJson(Json j) => GroupMessagesReply(
        groupId: _str(j, 'group_id'),
        messages: [for (final m in _list(j, 'messages')) GroupMessage.fromJson(m)],
      );

  final String groupId;
  final List<GroupMessage> messages;
}

/// `group_sent`.
final class GroupSentReply extends Reply {
  const GroupSentReply({required this.groupId, required this.id, this.fileId});

  factory GroupSentReply.fromJson(Json j) =>
      GroupSentReply(groupId: _str(j, 'group_id'), id: _str(j, 'id'), fileId: _optStr(j, 'file_id'));

  final String groupId;
  final String id;
  final String? fileId;
}

/// Event `group` (owner only, x-control/8 subscriptions): `invited`, `declined`, `joined`, `message` (with [message]),
/// `members`, `left`, `delivery` (with [delivery], addition D-191); the vocabulary may grow.
final class GroupEvent extends XEvent {
  const GroupEvent(
      {required this.groupId, required this.change, this.message, this.delivery, this.epoch, this.call, this.callStep});

  factory GroupEvent.fromJson(Json j) => GroupEvent(
        groupId: _str(j, 'group_id'),
        change: _optStr(j, 'change') ?? '',
        message: j['message'] is Map<String, Object?> ? GroupMessage.fromJson(_obj(j, 'message')) : null,
        delivery: j['delivery'] is Map<String, Object?> ? GroupDelivery.fromJson(_obj(j, 'delivery')) : null,
        epoch: _optInt(j, 'epoch'),
        call: j['call'] is Map<String, Object?> ? GroupCallInfo.fromJson(_obj(j, 'call')) : null,
        callStep: j['call_step'] is Map<String, Object?> ? GroupCallStep.fromJson(_obj(j, 'call_step')) : null,
      );

  /// The group's new MLS epoch, with `change = "epoch"` (D-202): every call key of the group changed.
  final int? epoch;

  /// The call after a step, with `change = "call"` (D-210).
  final GroupCallInfo? call;
  final GroupCallStep? callStep;

  final String groupId;
  final String change;
  final GroupMessage? message;

  /// The new count of one of the owner's messages, with `delivery`.
  final GroupDelivery? delivery;
}

/// One participant of a group call (D-210): [sid] is the identity its media carries at the SFU, [index] and [ctx]
/// what its frame key is derived from (in the phone's process only).
final class GroupCallParticipant {
  const GroupCallParticipant({
    required this.memberId,
    required this.sid,
    required this.ctx,
    this.contact,
    this.linkId,
    this.you = false,
    this.index,
    this.joinedAt = 0,
  });

  factory GroupCallParticipant.fromJson(Json j) => GroupCallParticipant(
        memberId: _str(j, 'member_id'),
        sid: _str(j, 'sid'),
        ctx: _int(j, 'ctx'),
        contact: _optStr(j, 'contact'),
        linkId: _optStr(j, 'link_id'),
        you: _bool(j, 'you'),
        index: _optInt(j, 'index'),
        joinedAt: _optInt(j, 'joined_at') ?? 0,
      );

  final String memberId;
  final String sid;
  final int ctx;

  /// The member's contact on this node (contact data), when there is one.
  final String? contact;
  final String? linkId;
  final bool you;
  final int? index;
  final int joinedAt;
}

/// A group call as the daemon sees it (D-210).
final class GroupCallInfo {
  const GroupCallInfo({
    required this.groupId,
    required this.callId,
    required this.room,
    required this.running,
    this.startedBy,
    this.startedAt = 0,
    this.video = false,
    this.sfu,
    this.participants = const [],
  });

  factory GroupCallInfo.fromJson(Json j) => GroupCallInfo(
        groupId: _str(j, 'group_id'),
        callId: _str(j, 'call_id'),
        room: _str(j, 'room'),
        running: _bool(j, 'running'),
        startedBy: _optStr(j, 'started_by'),
        startedAt: _optInt(j, 'started_at') ?? 0,
        video: _bool(j, 'video'),
        sfu: _optStr(j, 'sfu'),
        participants: [for (final p in _list(j, 'participants')) GroupCallParticipant.fromJson(p)],
      );

  final String groupId;
  final String callId;
  final String room;
  final bool running;
  final String? startedBy;
  final int startedAt;
  final bool video;
  final String? sfu;
  final List<GroupCallParticipant> participants;

  /// This node is in the call.
  bool get includesYou => participants.any((p) => p.you);
}

/// A step of a group call, with the `group` event `call` (D-210).
final class GroupCallStep {
  const GroupCallStep({required this.step, required this.memberId, this.contact, this.you = false});
  factory GroupCallStep.fromJson(Json j) => GroupCallStep(
        step: _str(j, 'step'),
        memberId: _str(j, 'member_id'),
        contact: _optStr(j, 'contact'),
        you: _bool(j, 'you'),
      );

  /// `start`, `join` or `leave`.
  final String step;
  final String memberId;
  final String? contact;
  final bool you;
}

/// `group_call`: what this device needs to connect to the call's SFU. The token is a credential (never logged).
final class GroupCallJoinedReply extends Reply {
  const GroupCallJoinedReply({
    required this.call,
    required this.identity,
    required this.ctx,
    required this.token,
    required this.tokenExpires,
    this.iceServers = const [],
  });

  factory GroupCallJoinedReply.fromJson(Json j) => GroupCallJoinedReply(
        call: GroupCallInfo.fromJson(_obj(j, 'call')),
        identity: _str(j, 'identity'),
        ctx: _int(j, 'ctx'),
        token: _str(j, 'token'),
        tokenExpires: _optInt(j, 'token_expires') ?? 0,
        iceServers: [for (final s in _list(j, 'ice_servers')) IceServer.fromJson(s)],
      );

  final GroupCallInfo call;
  final String identity;
  final int ctx;
  final String token;
  final int tokenExpires;

  /// TURN relays for when UDP to the SFU is blocked.
  final List<IceServer> iceServers;

  @override
  String toString() => 'GroupCallJoinedReply(${call.callId}, ctx $ctx)';
}

/// `group_calls`.
final class GroupCallsReply extends Reply {
  const GroupCallsReply({required this.groupId, required this.calls});
  factory GroupCallsReply.fromJson(Json j) => GroupCallsReply(
        groupId: _str(j, 'group_id'),
        calls: [for (final c in _list(j, 'calls')) GroupCallInfo.fromJson(c)],
      );
  final String groupId;
  final List<GroupCallInfo> calls;
}

/// `group_call_sfu`: whether this node has an SFU for group calls (D-210).
final class GroupCallSfuReply extends Reply {
  const GroupCallSfuReply(this.sfu);
  final bool sfu;
}
