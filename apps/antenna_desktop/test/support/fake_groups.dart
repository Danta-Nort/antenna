// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's group conversations (x-control/8 additions, CONTROL §40). The groups, their members and lines are
// set by the test (or `demoFamily`), and the owner's commands move them the way the daemon does on this node: create
// makes a group with only this node as admin, invite needs a contact the test lets in, a send adds an own message
// (a file also becomes an outgoing file record on every member's link), remove and leave write the system lines this
// node would. A fake older than v8, or one without [FakeGroups.groupsEnabled] (a daemon built before groups),
// refuses every command as an unknown variant.

import 'dart:typed_data';

import 'package:antenna_desktop/protocol/x_control.dart';

import 'fake_pictures.dart' show fakeRebuiltJpeg;
import 'fixtures.dart' show fixedNow;

/// The demo's "now" in ms.
final groupNow = fixedNow.millisecondsSinceEpoch;

String _hex(int n, [int len = 64]) => n.toRadixString(16).padLeft(len, '0');

/// Member IDs of the demo: you, then the others.
String demoMember(int n) => '${_hex(n, 8)}${'a' * 56}';

/// A group ID of the demo.
String demoGroupId(int n) => 'f0${_hex(n, 62)}';

/// A text message of the demo.
GroupMessage demoText(int n, String text,
        {String? contact, String? linkId, bool own = false, int minutesAgo = 0, (int, int)? delivered}) =>
    GroupMessage(
      id: demoTextId(n),
      author: own ? demoMember(0) : demoMember(n % 7 + 1),
      contact: contact,
      linkId: linkId,
      own: own,
      ts: groupNow - minutesAgo * 60000,
      kind: 'text',
      text: text,
      delivery: delivered == null
          ? null
          : GroupDelivery(id: demoTextId(n), deliveredTo: delivered.$1, recipients: delivered.$2),
    );

/// The ID of [demoText] `n`.
String demoTextId(int n) => 'c0${_hex(n, 62)}';

/// A system line of the demo.
GroupMessage demoLine(int n, GroupLine line, {int minutesAgo = 0}) => GroupMessage(
      id: 'e0${_hex(n, 62)}',
      author: line.member,
      ts: groupNow - minutesAgo * 60000,
      kind: 'event',
      line: line,
    );

/// A photo or video message of the demo; its file record is the test's.
GroupMessage demoFileMessage(int n, String fileId,
        {String name = 'IMG_0001.heic',
        String mime = 'image/heic',
        String? contact,
        String? linkId,
        bool own = false,
        int minutesAgo = 0,
        int? width = 4032,
        int? height = 3024,
        int? durationMs}) =>
    GroupMessage(
      id: 'd0${_hex(n, 62)}',
      author: own ? demoMember(0) : demoMember(n % 7 + 1),
      contact: contact,
      linkId: linkId,
      own: own,
      ts: groupNow - minutesAgo * 60000,
      kind: 'file',
      fileName: name,
      file: GroupFileRef(
          id: fileId, size: 3000000, senderMime: mime, width: width, height: height, durationMs: durationMs, linkId: linkId),
    );

/// "Family": this node is a member, Alice (the admin, a contact) and a member this node has no link with. [admin]:
/// this node made the group (the sequencer); [coAdmin]: Alice made this node an admin too (D-197).
GroupInfo demoFamily(
        {String name = 'Family',
        bool admin = false,
        bool coAdmin = false,
        String status = GroupStatus.member,
        int id = 1,
        bool muted = false,
        bool blocked = false,
        List<String> alsoInvitedBy = const []}) =>
    GroupInfo(
      groupId: demoGroupId(id),
      name: name,
      status: status,
      epoch: 3,
      sequencer: admin,
      admin: admin || coAdmin,
      muted: muted,
      blocked: blocked,
      invitedBy: status == GroupStatus.invited ? 'alice' : null,
      alsoInvitedBy: alsoInvitedBy,
      members: status != GroupStatus.member
          ? const []
          : [
              GroupMember(memberId: demoMember(0), you: true, sequencer: admin, admin: admin || coAdmin),
              GroupMember(memberId: demoMember(1), contact: 'alice', linkId: 'a1' * 16, sequencer: !admin),
              GroupMember(memberId: demoMember(2)),
            ],
    );

mixin FakeGroups {
  // From FakeDaemon.
  List<String> get calls;
  int get protoVersion;
  List<ContactInfo> get contactList;
  Map<String, FileInfo> get fileMap;
  // From FakePictures: a group photo is served by `picture_photo` like a profile photo.
  Map<String, Uint8List> get photoMap;

  /// This daemon has groups (with `protoVersion` 8). On by default: no group changes no frame.
  bool groupsEnabled = true;

  /// The groups, newest first.
  final List<GroupInfo> groupList = [];

  /// Each group's lines, oldest first.
  final Map<String, List<GroupMessage>> groupLinesMap = {};

  /// Contacts (labels or link IDs) whose node cannot take an invitation, with the error it gets.
  final Map<String, XControlException> inviteRefusals = {};

  /// `group_send_file` requests as the window sent them.
  final List<GroupSendFileRequest> groupFileSends = [];

  /// `group_photo` requests as the window sent them.
  final List<GroupPhotoRequest> groupPhotoCalls = [];

  /// `group_message_status` answers by message ID (D-191); a message missing here is `not_found`.
  final Map<String, GroupMessageStatusReply> groupStatusMap = {};

  /// `group_read` requests as the window sent them (D-198).
  final List<GroupReadRequest> groupReads = [];

  /// Group calls by group ID (D-210): what `group_calls` lists; start, join and leave change them as the daemon would.
  final Map<String, GroupCallInfo> groupCallMap = {};

  /// The SFU this fake node has; `null`: `group_call_start` and `group_call_join` are `unavailable`.
  String? groupCallSfu = 'wss://sfu.example.com';

  /// Group-call requests as the window sent them.
  final List<GroupRequest> groupCallRequests = [];

  /// This node's identity and context for the next start or join, and the leaf it holds.
  String groupCallIdentity = '00000000000000aa';
  int groupCallCtx = 7;
  int groupCallIndex = 0;

  /// The ID of the next call this node starts.
  String groupCallNextId = 'c0' * 16;

  /// `group_admin` and `group_set` requests as the window sent them (D-197).
  final List<GroupRequest> groupInfoCalls = [];

  /// A daemon from before D-197/D-198: `group_admin`, `group_set` and `group_read` are unknown to it.
  bool groupInfoEnabled = true;

  /// Every `group_send`, as the window sent it.
  final List<GroupSendRequest> groupSends = [];

  /// Fail the next `group_send_file` calls with this error (one per call), then succeed.
  final List<XControlException> groupFileFailures = [];

  int _seq = 100;

  Future<Reply> groupCall(GroupRequest r) async {
    if (protoVersion < 8 || !groupsEnabled) {
      throw XControlException(XErrorCode.unknownCommand, 'unknown variant `${r.cmd}`');
    }
    switch (r) {
      case GroupListRequest():
        return GroupsReply(List.of(groupList));
      case GroupCreateRequest(:final name):
        final g = GroupInfo(
          groupId: demoGroupId(++_seq),
          name: name,
          status: GroupStatus.member,
          epoch: 1,
          sequencer: true,
          members: [GroupMember(memberId: demoMember(0), you: true, sequencer: true)],
        );
        groupList.insert(0, g);
        groupLinesMap[g.groupId] = [demoLine(++_seq, GroupLine(change: 'created', member: demoMember(0), you: true))];
        return GroupReply(g);
      case GroupInviteRequest(:final group, :final contact):
        final g = _group(group);
        final c = contactList.where((c) => c.linkId == contact || c.label == contact).firstOrNull;
        if (c == null) throw const XControlException(XErrorCode.notFound, 'no such contact');
        final refused = inviteRefusals[c.label] ?? inviteRefusals[c.linkId];
        if (refused != null) throw refused;
        return GroupReply(g);
      case GroupAcceptRequest(:final group):
        return GroupReply(_set(_group(group), status: GroupStatus.joining));
      case GroupDeclineRequest(:final group):
        final g = _group(group);
        groupList.remove(g);
        return GroupReply(_copy(g, status: GroupStatus.declined));
      case GroupSendRequest(:final group, :final text, :final replyTo):
        final g = _group(group);
        if (!g.isMember) throw const XControlException(XErrorCode.readOnly, 'not a member any more');
        groupSends.add(r);
        final quoted = replyTo == null ? null : groupLinesMap[g.groupId]?.where((x) => x.id == replyTo).firstOrNull;
        final plain = demoText(++_seq, text, own: true);
        final m = replyTo == null
            ? plain
            : GroupMessage(
                id: plain.id,
                author: plain.author,
                own: true,
                ts: plain.ts,
                kind: 'text',
                text: text,
                reply: ReplyView(
                    id: replyTo,
                    snippet: quoted?.text ?? '',
                    own: quoted?.own ?? false,
                    found: quoted != null,
                    author: quoted?.author,
                    contact: quoted?.contact),
              );
        groupLinesMap.putIfAbsent(g.groupId, () => []).add(m);
        return GroupSentReply(groupId: g.groupId, id: m.id);
      case GroupSendFileRequest():
        groupFileSends.add(r);
        if (groupFileFailures.isNotEmpty) throw groupFileFailures.removeAt(0);
        final g = _group(r.group);
        final fileId = 'f1${_hex(++_seq, 30)}';
        final name = r.name ?? r.path.split('/').last;
        final lower = name.toLowerCase();
        final mime = lower.endsWith('.mov')
            ? 'video/quicktime'
            : lower.endsWith('.mp4')
                ? 'video/mp4'
                : 'image/heic';
        final m = demoFileMessage(++_seq, fileId, name: name, mime: mime, own: true);
        groupLinesMap.putIfAbsent(g.groupId, () => []).add(m);
        final link = g.members.where((x) => x.linkId != null).firstOrNull?.linkId ?? '';
        fileMap[fileId] = FileInfo(
          id: fileId,
          contact: 'alice',
          linkId: link,
          direction: 'out',
          name: name,
          size: 3000000,
          blake3: '00' * 32,
          state: 'offered',
          createdMs: groupNow,
          senderMime: mime,
          messageId: m.id,
        );
        return GroupSentReply(groupId: g.groupId, id: m.id, fileId: fileId);
      case GroupRemoveRequest(:final group, :final member):
        final g = _group(group);
        if (!g.admin) throw const XControlException(XErrorCode.forbidden, 'only an admin removes');
        if (g.members.any((x) => x.memberId == member && x.creator)) {
          throw const XControlException(XErrorCode.badRequest, 'the creator cannot be removed');
        }
        final gone = g.members.firstWhere((x) => x.memberId == member);
        final next = _set(g, members: [for (final x in g.members) if (x.memberId != member) x]);
        groupLinesMap.putIfAbsent(g.groupId, () => []).add(demoLine(
            ++_seq,
            GroupLine(
                change: 'removed',
                member: member,
                contact: gone.contact,
                linkId: gone.linkId,
                by: demoMember(0),
                byYou: true)));
        return GroupReply(next);
      case GroupLeaveRequest(:final group):
        final g = _group(group);
        groupLinesMap
            .putIfAbsent(g.groupId, () => [])
            .add(demoLine(++_seq, GroupLine(change: 'left', member: demoMember(0), you: true)));
        return GroupReply(_set(g, status: GroupStatus.left, members: const []));
      case GroupRenameRequest(:final group, :final name):
        final g = _group(group);
        if (!g.admin) throw const XControlException(XErrorCode.forbidden, 'only an admin renames');
        if (name.trim().isEmpty) throw const XControlException(XErrorCode.badRequest, 'a group name is 1…128 bytes');
        groupLinesMap.putIfAbsent(g.groupId, () => []).add(demoLine(
            ++_seq, GroupLine(change: 'renamed', member: demoMember(0), you: true, name: name.trim())));
        return GroupReply(_set(g, name: name.trim()));
      case GroupPhotoRequest(:final group, :final path, :final remove):
        final g = _group(group);
        if (!g.admin) throw const XControlException(XErrorCode.forbidden, 'only an admin sets the photo');
        groupPhotoCalls.add(r);
        String? id;
        if (!remove && path != null) {
          id = 'b7${_hex(++_seq, 14)}';
          photoMap[id] = fakeRebuiltJpeg;
        }
        groupLinesMap.putIfAbsent(g.groupId, () => []).add(demoLine(
            ++_seq, GroupLine(change: remove ? 'photo_removed' : 'photo', member: demoMember(0), you: true)));
        return GroupReply(_set(g, photo: id, clearPhoto: remove));
      case GroupAdminRequest(:final group, :final member, :final admin):
        _infoKnown(r);
        groupInfoCalls.add(r);
        final g = _group(group);
        if (!g.admin) throw const XControlException(XErrorCode.forbidden, 'only an admin changes roles');
        final target = g.members.firstWhere((x) => x.memberId == member,
            orElse: () => throw const XControlException(XErrorCode.notFound, 'no such member'));
        if (target.creator) throw const XControlException(XErrorCode.badRequest, 'the creator is always an admin');
        groupLinesMap.putIfAbsent(g.groupId, () => []).add(demoLine(
            ++_seq,
            GroupLine(
                change: admin ? 'admin_added' : 'admin_removed',
                member: member,
                contact: target.contact,
                linkId: target.linkId,
                by: demoMember(0),
                byYou: true)));
        return GroupReply(_set(g, members: [
          for (final x in g.members)
            x.memberId == member
                ? GroupMember(
                    memberId: x.memberId,
                    contact: x.contact,
                    linkId: x.linkId,
                    you: x.you,
                    sequencer: x.sequencer,
                    admin: admin,
                    creator: x.creator)
                : x,
        ]));
      case GroupSetRequest(:final group, :final muted, :final blocked):
        _infoKnown(r);
        groupInfoCalls.add(r);
        final g = _group(group);
        var next = g.withFlags(muted: blocked == true ? true : muted, blocked: blocked);
        if (blocked == true && g.isMember) {
          groupLinesMap
              .putIfAbsent(g.groupId, () => [])
              .add(demoLine(++_seq, GroupLine(change: 'left', member: demoMember(0), you: true)));
          next = _copy(next, status: GroupStatus.left, members: const []);
        }
        groupList[groupList.indexOf(g)] = next;
        return GroupReply(next);
      case GroupReadRequest():
        _infoKnown(r);
        groupReads.add(r);
        return const DoneReply(DaemonState.unknown);
      case GroupMessageStatusRequest(:final id):
        final st = groupStatusMap[id];
        if (st == null) throw const XControlException(XErrorCode.notFound, 'no such message of yours in this group');
        return st;
      case GroupCallStartRequest(:final group, :final video):
        groupCallRequests.add(r);
        final g = _group(group);
        final sfu = groupCallSfu;
        if (sfu == null) throw const XControlException(XErrorCode.unavailable, 'no server for group calls');
        if (groupCallMap[g.groupId]?.running ?? false) {
          throw const XControlException(XErrorCode.busy, 'a call of this group is running: join it');
        }
        final c = GroupCallInfo(
            groupId: g.groupId,
            callId: groupCallNextId,
            room: groupCallNextId,
            running: true,
            startedBy: demoMember(0),
            video: video,
            sfu: sfu,
            participants: [_me()]);
        groupCallMap[g.groupId] = c;
        return _joined(c);
      case GroupCallJoinRequest(:final group, :final call):
        groupCallRequests.add(r);
        final g = _group(group);
        final c = groupCallMap[g.groupId];
        if (c == null || c.callId != call || !c.running) {
          throw const XControlException(XErrorCode.notFound, 'no such call running in this group');
        }
        if (groupCallSfu == null) throw const XControlException(XErrorCode.unavailable, 'no server for group calls');
        if (c.participants.where((p) => !p.you).length >= 4) {
          throw const XControlException(XErrorCode.busy, 'a group call takes at most 4 people');
        }
        final next = _withParticipants(c, [for (final p in c.participants) if (!p.you) p, _me()]);
        groupCallMap[g.groupId] = next;
        return _joined(next);
      case GroupCallLeaveRequest(:final group, :final call):
        groupCallRequests.add(r);
        final g = _group(group);
        final c = groupCallMap[g.groupId];
        if (c == null || c.callId != call) throw const XControlException(XErrorCode.notFound, 'not in that call');
        final rest = [for (final p in c.participants) if (!p.you) p];
        groupCallMap[g.groupId] = _withParticipants(c, rest);
        return const DoneReply(DaemonState.unknown);
      case GroupCallSfuRequest(:final url):
        groupCallRequests.add(r);
        groupCallSfu = url;
        return const GroupCallSfuReply(true);
      case GroupCallSfuStatusRequest():
        return GroupCallSfuReply(groupCallSfu != null);
      case GroupCallsRequest(:final group):
        final g = _group(group);
        final c = groupCallMap[g.groupId];
        return GroupCallsReply(groupId: g.groupId, calls: [?c]);
      case GroupMessagesRequest(:final group, :final limit):
        final g = _group(group);
        final all = groupLinesMap[g.groupId] ?? const [];
        final n = limit ?? 50;
        return GroupMessagesReply(groupId: g.groupId, messages: all.length <= n ? List.of(all) : all.sublist(all.length - n));
    }
  }

  GroupCallParticipant _me() => GroupCallParticipant(
      memberId: demoMember(0), sid: groupCallIdentity, ctx: groupCallCtx, you: true, index: groupCallIndex);

  GroupCallInfo _withParticipants(GroupCallInfo c, List<GroupCallParticipant> ps) => GroupCallInfo(
      groupId: c.groupId,
      callId: c.callId,
      room: c.room,
      running: ps.isNotEmpty,
      startedBy: c.startedBy,
      startedAt: c.startedAt,
      video: c.video,
      sfu: c.sfu,
      participants: ps);

  GroupCallJoinedReply _joined(GroupCallInfo c) => GroupCallJoinedReply(
      call: c, identity: groupCallIdentity, ctx: groupCallCtx, token: 'header.claims.signature', tokenExpires: 1);

  void _infoKnown(GroupRequest r) {
    if (!groupInfoEnabled) throw XControlException(XErrorCode.unknownCommand, 'unknown variant `${r.cmd}`');
  }

  GroupInfo _group(String id) => groupList.firstWhere((g) => g.groupId.startsWith(id),
      orElse: () => throw const XControlException(XErrorCode.notFound, 'no such group'));

  GroupInfo _copy(GroupInfo g,
          {String? status, List<GroupMember>? members, String? name, String? photo, bool clearPhoto = false}) =>
      GroupInfo(
        groupId: g.groupId,
        name: name ?? g.name,
        status: status ?? g.status,
        invitedBy: g.invitedBy,
        epoch: g.epoch,
        sequencer: g.sequencer,
        members: members ?? g.members,
        held: g.held,
        photo: clearPhoto ? null : (photo ?? g.photo),
        waiting: g.waiting,
        admin: g.admin,
        muted: g.muted,
        blocked: g.blocked,
      );

  GroupInfo _set(GroupInfo g,
      {String? status, List<GroupMember>? members, String? name, String? photo, bool clearPhoto = false}) {
    final next = _copy(g, status: status, members: members, name: name, photo: photo, clearPhoto: clearPhoto);
    groupList[groupList.indexOf(g)] = next;
    return next;
  }
}
