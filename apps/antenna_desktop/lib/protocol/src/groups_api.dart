// SPDX-License-Identifier: AGPL-3.0-only
// The owner's group commands (x-control/8 additions, CONTROL §40) on any [XDaemon]: typed calls over `call`, so the
// socket client and the test daemons share one implementation.

import 'dart:typed_data';

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

T _as<T extends Reply>(Reply r) {
  if (r is T) return r;
  throw XProtocolException('expected ${T.toString()}, got ${r.runtimeType}');
}

extension GroupCommands on XDaemon {
  Future<List<GroupInfo>> groupList() async => _as<GroupsReply>(await call(const GroupListRequest())).groups;

  Future<GroupInfo> groupCreate(String name) async => _as<GroupReply>(await call(GroupCreateRequest(name))).group;

  Future<GroupInfo> groupInvite(String group, String contact) async =>
      _as<GroupReply>(await call(GroupInviteRequest(group: group, contact: contact))).group;

  Future<GroupInfo> groupAccept(String group) async => _as<GroupReply>(await call(GroupAcceptRequest(group))).group;

  Future<GroupInfo> groupDecline(String group) async => _as<GroupReply>(await call(GroupDeclineRequest(group))).group;

  Future<GroupSentReply> groupSend(String group, String text, {String? replyTo}) async =>
      _as<GroupSentReply>(await call(GroupSendRequest(group: group, text: text, replyTo: replyTo)));

  Future<GroupSentReply> groupSendFile(String group, String path,
          {String? name, bool original = true, int? width, int? height, int? durationMs, Uint8List? posterJpeg}) async =>
      _as<GroupSentReply>(await call(GroupSendFileRequest(
          group: group,
          path: path,
          name: name,
          original: original,
          width: width,
          height: height,
          durationMs: durationMs,
          posterJpeg: posterJpeg)));

  Future<GroupInfo> groupRemove(String group, String member) async =>
      _as<GroupReply>(await call(GroupRemoveRequest(group: group, member: member))).group;

  Future<GroupInfo> groupLeave(String group) async => _as<GroupReply>(await call(GroupLeaveRequest(group))).group;

  Future<GroupInfo> groupRename(String group, String name) async =>
      _as<GroupReply>(await call(GroupRenameRequest(group: group, name: name))).group;

  Future<GroupInfo> groupPhoto(String group, {String? path, bool remove = false}) async =>
      _as<GroupReply>(await call(GroupPhotoRequest(group: group, path: path, remove: remove))).group;

  Future<List<GroupMessage>> groupMessages(String group, {int? limit}) async =>
      _as<GroupMessagesReply>(await call(GroupMessagesRequest(group, limit: limit))).messages;

  /// Who has one of this node's messages (addition, D-191).
  Future<GroupMessageStatusReply> groupMessageStatus(String group, {String? id}) async =>
      _as<GroupMessageStatusReply>(await call(GroupMessageStatusRequest(group, id: id)));

  /// An admin makes a member an admin or takes it back (D-197).
  Future<GroupInfo> groupAdmin(String group, String member, {required bool admin}) async =>
      _as<GroupReply>(await call(GroupAdminRequest(group: group, member: member, admin: admin))).group;

  /// The owner mutes or blocks a group (D-197).
  Future<GroupInfo> groupSet(String group, {bool? muted, bool? blocked}) async =>
      _as<GroupReply>(await call(GroupSetRequest(group, muted: muted, blocked: blocked))).group;

  /// The opened chat shows the members' messages up to [id] (D-198).
  Future<void> groupRead(String group, String id) async {
    await call(GroupReadRequest(group: group, id: id));
  }

  /// Starts a call of the group on this node's SFU (D-210); the members' devices ring.
  Future<GroupCallJoinedReply> groupCallStart(String group, {bool video = false}) async =>
      _as<GroupCallJoinedReply>(await call(GroupCallStartRequest(group, video: video)));

  /// Joins a running call (D-210).
  Future<GroupCallJoinedReply> groupCallJoin(String group, String callId) async =>
      _as<GroupCallJoinedReply>(await call(GroupCallJoinRequest(group: group, call: callId)));

  /// Leaves a call (D-210).
  Future<void> groupCallLeave(String group, String callId) async {
    await call(GroupCallLeaveRequest(group: group, call: callId));
  }

  /// The group's calls of the last 3 hours (D-210).
  Future<List<GroupCallInfo>> groupCalls(String group) async =>
      _as<GroupCallsReply>(await call(GroupCallsRequest(group))).calls;

  /// Sets this node's SFU for group calls (D-210): a private build's configuration, like its relay grant.
  Future<bool> groupCallSfu({required String url, required String key, required String secret}) async =>
      _as<GroupCallSfuReply>(await call(GroupCallSfuRequest(url: url, key: key, secret: secret))).sfu;

  /// Whether this node has an SFU for group calls (D-210); never its URL, key or secret.
  Future<bool> groupCallSfuSet() async => _as<GroupCallSfuReply>(await call(const GroupCallSfuStatusRequest())).sfu;
}
