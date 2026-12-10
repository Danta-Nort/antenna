// SPDX-License-Identifier: AGPL-3.0-only
// Group conversations in the window and the phone (CONTROL §40, GROUPS.md §7; experimental with D-153…D-156, D-172).
// The daemon has the groups, their members, messages and system lines (`group_list`, `group_messages`) and says when
// something changed (the `group` event); the window keeps what it read and asks again on an event. Nothing about a
// group is the window's own except what only the window can know: which message the owner read last (kept in
// `group_reads.json` next to `chat_prefs.json`, never sent) and the photos and videos it is sending now.
//
// - Creating a group is `group_create` and a `group_invite` per contact picked (the creator is the admin, D-155);
//   each contact's node joins when its owner accepts.
// - Photos and videos go one after another through `group_send_file`, as the original by default (D-159, the phone's
//   Original/Smaller setting): the daemon encrypts each once for every member (D-172). The window says how far it got.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../host/media_show.dart';
import '../host/smaller_media.dart';
import '../protocol/x_control.dart';
import 'chat_prefs.dart';
import 'chat_rows.dart' show groupRowId;
import 'media.dart';

/// One photo or video the window sends to a group.
final class GroupSendItem {
  GroupSendItem(this.path, {this.original = false, this.onSent}) : name = path.split(Platform.pathSeparator).last;

  /// The picked file (the picker's untouched copy of the original).
  final String path;
  final String name;

  /// Always the original, whatever the batch's choice (a video message is never re-encoded, D-213).
  final bool original;

  /// Told the file's ID once it went.
  final void Function(String path, String fileId)? onSent;
  GroupSendState state = GroupSendState.waiting;

  /// Why it did not go (an [XControlException], [XClientException] or [SmallerMediaException]).
  Object? error;

  /// The daemon's file ID once it went.
  String? fileId;
}

enum GroupSendState { waiting, preparing, sent, failed }

/// How far a batch of photos and videos got: [done] of [total] went or failed; [failed] of them failed.
typedef GroupSendProgress = ({int done, int total, int failed});

mixin GroupsMixin on ChangeNotifier {
  XDaemon get daemon;
  int get daemonProto;
  Map<String, FileInfo> get files;
  ChatPrefsStore? get chatPrefsStore;

  /// The phone's row of a chat was opened ([ChatRowsMixin]): a group marked unread is read now.
  void rowOpened(String row);

  /// Photos and videos go in original quality unless the owner chose Smaller (D-159).
  bool get mediaOriginalDefault;
  Future<void> refreshFiles();
  void noteGroupFileSent(String fileId, {String? origin, Uint8List? previewBytes, Iterable<String> links});
  Uint8List? previewBytesFor(String path);
  void safeNotify();
  void daemonFailed(Object e);

  /// The person can see the app now (`AppModel.appInFront`): a group's message that comes while not is new (T-19).
  bool get appInFront;

  /// The local agent on screen (`LocalModelsMixin`): a group opened takes its place.
  String? get selectedLocalAgent;
  set selectedLocalAgent(String? name);

  /// The daemon has group conversations (`null`: not asked yet; `false`: a daemon from before them).
  bool? groupsSupported;

  /// Newest first, as the daemon lists them.
  List<GroupInfo> groups = const [];

  /// Each group's latest messages and system lines, oldest first.
  final Map<String, List<GroupMessage>> groupLines = {};

  /// The group on screen (the phone's chat page or the right pane), if any.
  String? openGroupId;

  /// Photos and videos being sent, per group, in the order they go.
  final Map<String, List<GroupSendItem>> groupSending = {};
  final Set<String> _sendLoops = {};

  /// The last message the owner saw per group (message ID), kept on this device.
  final Map<String, String> _readUpTo = {};
  bool _readsLoaded = false;

  /// How many messages [groupMessages] reads at a time.
  static const groupPage = 200;

  GroupInfo? groupById(String id) {
    for (final g in groups) {
      if (g.groupId == id) return g;
    }
    return null;
  }

  /// The groups shown in the chat list: invitations, groups this node is in and those it left (read-only history).
  List<GroupInfo> get listedGroups => [for (final g in groups) if (g.status != GroupStatus.declined) g];

  /// Asks the daemon for the groups. A daemon without groups (`unknown_command`, or older than x-control/8) is not
  /// asked again until the next daemon.
  Future<void> refreshGroups() async {
    if (daemonProto < 8 || groupsSupported == false) return;
    try {
      groups = await daemon.groupList();
      groupsSupported = true;
      _loadReads();
      // The latest line of every group for its row; a group's page loads in full when it opens
      for (final g in groups) {
        if (g.isMember || g.hasLeft) unawaited(loadGroupMessages(g.groupId));
      }
      safeNotify();
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand ||
          e.code == XErrorCode.notImplemented ||
          e.code == XErrorCode.badRequest) {
        groupsSupported = false;
        safeNotify();
        return;
      }
      if (e.code == XErrorCode.loginRequired || e.code == XErrorCode.locked) daemonFailed(e);
    } on XClientException catch (e) {
      daemonFailed(e);
    }
  }

  /// Another daemon, locked keys: nothing is known any more.
  void clearGroups() {
    groupsSupported = null;
    groups = const [];
    groupLines.clear();
    openGroupId = null;
    groupSending.clear();
    _groupSeenTold.clear();
  }

  /// Reads a group's latest messages and lines.
  Future<void> loadGroupMessages(String id) async {
    try {
      final list = await daemon.groupMessages(id, limit: groupPage);
      groupLines[id] = list;
      // A group opened for the first time on this device starts read
      if (!_readUpTo.containsKey(id) && list.isNotEmpty) {
        _readUpTo[id] = list.last.id;
        _saveReads();
      }
      if (openGroupId == id && appInFront) markGroupRead(id, notify: false);
      safeNotify();
    } on XControlException catch (e) {
      debugPrint('groups: ${id.substring(0, 8)}: messages: ${e.code}');
    } on XClientException catch (e) {
      daemonFailed(e);
    }
  }

  /// The `group` event: a message comes with it, a new delivery count with `delivery`; anything else is read again.
  void onGroupEvent(GroupEvent e) {
    // A group call's step (D-210) changes nothing of the conversation; the call's state takes it (group_call.dart)
    if (e.change == 'call') return;
    final d = e.delivery;
    if (e.change == 'delivery' && d != null) {
      _setDelivery(e.groupId, d);
      return;
    }
    final m = e.message;
    if (e.change == 'message' && m != null) {
      final list = groupLines.putIfAbsent(e.groupId, () => []);
      if (!list.any((x) => x.id == m.id)) list.add(m);
      if (openGroupId == e.groupId && appInFront) markGroupRead(e.groupId, notify: false);
      // A member's photo or video is a file record of its own: its state comes with the `file` events
      if (m.file != null) unawaited(refreshFiles());
      return;
    }
    unawaited(() async {
      await refreshGroups();
      if (groupById(e.groupId) != null) await loadGroupMessages(e.groupId);
    }());
  }

  /// One of the owner's messages has a new count (D-191). A message this window has not read is left for its page.
  void _setDelivery(String groupId, GroupDelivery d) {
    final list = groupLines[groupId];
    if (list == null) return;
    final i = list.indexWhere((m) => m.id == d.id);
    if (i < 0) return;
    list[i] = list[i].withDelivery(d);
    safeNotify();
  }

  /// Who has one of the owner's messages, member by member (D-191); its count in the conversation follows the answer.
  Future<GroupMessageStatusReply> groupMessageStatus(String groupId, String id) async {
    final r = await daemon.groupMessageStatus(groupId, id: id);
    _setDelivery(groupId, GroupDelivery(id: r.id, deliveredTo: r.deliveredTo, recipients: r.recipients));
    return r;
  }

  /// The group's lines, oldest first (empty before they are read).
  List<GroupMessage> linesOf(String id) => groupLines[id] ?? const [];

  /// The latest message or line of a group, for its row in the list.
  GroupMessage? lastLineOf(String id) {
    final list = groupLines[id];
    if (list == null) return null;
    for (final m in list.reversed) {
      if (m.kind == 'text' || m.kind == 'file' || m.kind == 'event') return m;
    }
    return null;
  }

  /// Messages from others after the last one the owner saw.
  int groupUnread(String id) {
    final list = groupLines[id];
    if (list == null || list.isEmpty) return 0;
    final read = _readUpTo[id];
    var start = 0;
    if (read != null) {
      final at = list.lastIndexWhere((m) => m.id == read);
      // The last one seen dropped out of the page: how many came since is not known here, so none is counted
      if (at < 0) return 0;
      start = at + 1;
    }
    return list.skip(start).where((m) => !m.own && (m.kind == 'text' || m.kind == 'file')).length;
  }

  /// The owner sees the group: everything in it so far is read.
  void markGroupRead(String id, {bool notify = true}) {
    final list = groupLines[id];
    if (list == null || list.isEmpty) return;
    if (_readUpTo[id] == list.last.id) return;
    _readUpTo[id] = list.last.id;
    _saveReads();
    if (notify) safeNotify();
  }

  /// The last message from others each opened group told the daemon about (D-198).
  final Map<String, String> _groupSeenTold = {};

  /// A daemon from before D-198 refused `group_read`: not sent again to it.
  bool _groupReadRefused = false;

  /// The opened group chat is on screen (GroupChatView, D-198): the person sees the members' messages, so the daemon
  /// tells them who read what (`group_read`). The one call that does: the chat list, a peek, a notification or the
  /// unread mark of this window (`markGroupRead`) tell nobody.
  Future<void> groupSeen(String id) async {
    // What came while the app was not in front is read now that the group is seen
    markGroupRead(id);
    if (_groupReadRefused || groupsSupported != true || groupById(id)?.isMember != true) return;
    final list = groupLines[id];
    if (list == null) return;
    GroupMessage? last;
    for (final x in list.reversed) {
      if (!x.own && (x.kind == 'text' || x.kind == 'file')) {
        last = x;
        break;
      }
    }
    if (last == null || _groupSeenTold[id] == last.id) return;
    _groupSeenTold[id] = last.id;
    try {
      await daemon.groupRead(id, last.id);
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand || e.code == XErrorCode.badRequest || e.code == XErrorCode.notImplemented) {
        _groupReadRefused = true;
      }
    } on XClientException catch (_) {
      // The connection is down: the chat tells it again once it shows newer messages
      _groupSeenTold.remove(id);
    }
  }

  /// Opens a group on screen in place of a link's or a local agent's conversation (`null` closes it).
  void openGroup(String? id) {
    openGroupId = id;
    if (id != null) selectedLocalAgent = null;
    if (id != null) {
      rowOpened(groupRowId(id));
      markGroupRead(id, notify: false);
      unawaited(loadGroupMessages(id));
    }
    safeNotify();
  }

  /// A new group named [name] with the contacts [linkIds] invited. The group is made even when an invitation fails;
  /// the contacts whose invitation failed come back with the error, so the screen can say who and why.
  Future<(GroupInfo, Map<String, XControlException>)> createGroup(String name, List<String> linkIds) async {
    final g = await daemon.groupCreate(name);
    groups = [g, ...groups.where((x) => x.groupId != g.groupId)];
    groupsSupported = true;
    safeNotify();
    final failed = await inviteToGroup(g.groupId, linkIds);
    await loadGroupMessages(g.groupId);
    return (groupById(g.groupId) ?? g, failed);
  }

  /// Invites contacts one by one; returns those that failed with why.
  Future<Map<String, XControlException>> inviteToGroup(String id, List<String> linkIds) async {
    final failed = <String, XControlException>{};
    for (final l in linkIds) {
      try {
        _replace(await daemon.groupInvite(id, l));
      } on XControlException catch (e) {
        failed[l] = e;
      }
    }
    safeNotify();
    return failed;
  }

  /// The invitations asked about in this run of the app ([groupToAsk]).
  final Set<String> _askedToJoin = {};

  /// The first pending invitation that came as the group of a link the owner opened (D-197 as amended 2026-12-07) and
  /// was not asked about yet in this run: the screen asks "Join group X?" at once. Answered later, it stays in the
  /// list, and the next start of the app asks again.
  GroupInfo? get groupToAsk {
    for (final g in groups) {
      if (g.isInvited && g.byLink && !_askedToJoin.contains(g.groupId)) return g;
    }
    return null;
  }

  /// The screen asked about [id] ([groupToAsk]).
  void groupAsked(String id) => _askedToJoin.add(id);

  Future<void> acceptGroup(String id) async {
    _replace(await daemon.groupAccept(id));
    safeNotify();
  }

  Future<void> declineGroup(String id) async {
    await daemon.groupDecline(id);
    groups = [for (final g in groups) if (g.groupId != id) g];
    safeNotify();
  }

  /// The admin removes a member (by member ID).
  Future<void> removeFromGroup(String id, String memberId) async {
    _replace(await daemon.groupRemove(id, memberId));
    await loadGroupMessages(id);
  }

  /// The admin renames the group (D-175). Throws the daemon's error for the screen to say.
  Future<void> renameGroup(String id, String name) async {
    _replace(await daemon.groupRename(id, name));
    await loadGroupMessages(id);
  }

  /// The admin sets the group's photo from an image file the daemon reads ([path]), or removes it ([remove]).
  Future<void> setGroupPhoto(String id, {String? path, bool remove = false}) async {
    _replace(await daemon.groupPhoto(id, path: path, remove: remove));
    await loadGroupMessages(id);
  }

  Future<void> leaveGroup(String id) async {
    _replace(await daemon.groupLeave(id));
    await loadGroupMessages(id);
  }

  /// An admin makes [memberId] an admin or takes it back (D-197). Throws the daemon's error for the screen to say.
  Future<void> setGroupAdmin(String id, String memberId, {required bool admin}) async {
    _replace(await daemon.groupAdmin(id, memberId, admin: admin));
    await loadGroupMessages(id);
  }

  /// The owner mutes or unmutes the group's notifications (kept by the daemon for every window and the phone).
  Future<void> setGroupMuted(String id, bool muted) async {
    _replace(await daemon.groupSet(id, muted: muted));
    safeNotify();
  }

  /// The owner blocks the group (it leaves it and refuses its invitations from then on) or unblocks it.
  Future<void> setGroupBlocked(String id, bool blocked) async {
    _replace(await daemon.groupSet(id, blocked: blocked));
    await loadGroupMessages(id);
  }

  void _replace(GroupInfo g) {
    final i = groups.indexWhere((x) => x.groupId == g.groupId);
    groups = i < 0 ? [g, ...groups] : (List.of(groups)..[i] = g);
  }

  /// Sends a text; `false` when the daemon refused it (the composer keeps the text).
  Future<bool> sendGroupText(String id, String text, {String? replyTo}) async {
    try {
      final sent = await daemon.groupSend(id, text, replyTo: replyTo);
      // The event brings the message too; the reload covers a daemon that sends none for the owner's own writes
      if (!linesOf(id).any((m) => m.id == sent.id)) await loadGroupMessages(id);
      return true;
    } on XControlException catch (e) {
      debugPrint('groups: ${id.substring(0, 8)}: send: ${e.code}');
      return false;
    }
  }

  /// How far the photos and videos of [id] got; `null` when none is being sent.
  GroupSendProgress? groupSendProgress(String id) {
    final list = groupSending[id];
    if (list == null || list.isEmpty) return null;
    final done = list.where((i) => i.state == GroupSendState.sent || i.state == GroupSendState.failed).length;
    return (done: done, total: list.length, failed: list.where((i) => i.state == GroupSendState.failed).length);
  }

  /// Sends picked photos and videos to [id], one after another, as the originals unless [original] is `false` (or the
  /// owner's setting says Smaller). More picked while a batch runs join it. [caption] (the send review's, T-29) goes as
  /// the group's text right after them, once every one of them went: a failed one holds it until it is sent again or
  /// dismissed, so a caption never arrives without its photos. [onSent]: told each file's ID once it went (a video
  /// message keeps its take for this side's own circle, D-213).
  Future<void> sendGroupMedia(String id, List<String> paths,
      {bool? original, String? caption, void Function(String path, String fileId)? onSent}) async {
    if (paths.isEmpty) return;
    if (caption != null && caption.trim().isNotEmpty) _groupCaptions[id] = caption.trim();
    final keep = original ?? mediaOriginalDefault;
    final list = groupSending.putIfAbsent(id, () => []);
    // A finished batch is cleared when a new one starts
    if (list.every((i) => i.state == GroupSendState.sent)) list.clear();
    list.addAll([for (final p in paths) GroupSendItem(p, original: original == true, onSent: onSent)]);
    safeNotify();
    if (!_sendLoops.add(id)) return;
    try {
      while (true) {
        final next = list.where((i) => i.state == GroupSendState.waiting).firstOrNull;
        if (next == null) break;
        next.state = GroupSendState.preparing;
        safeNotify();
        await _sendOne(id, next, original: keep || next.original);
        safeNotify();
      }
    } finally {
      _sendLoops.remove(id);
    }
    await refreshFiles();
    await loadGroupMessages(id);
    if (list.every((i) => i.state == GroupSendState.sent)) groupSending.remove(id);
    await _sendGroupCaption(id);
    safeNotify();
  }

  /// Captions waiting for their photos to be sent to a group (group ID → text, T-29).
  final Map<String, String> _groupCaptions = {};

  /// Sends the caption waiting for [id]'s photos once none of them is still going or failed.
  Future<void> _sendGroupCaption(String id) async {
    if (_sendLoops.contains(id)) return;
    if (groupSending[id]?.any((i) => i.state != GroupSendState.sent) ?? false) return;
    final caption = _groupCaptions.remove(id);
    if (caption != null && !await sendGroupText(id, caption)) debugPrint('groups: ${id.substring(0, 8)}: caption not sent');
  }

  /// Sends the failed items of [id] again.
  Future<void> retryGroupMedia(String id) async {
    final failed = [for (final i in groupSending[id] ?? const <GroupSendItem>[]) if (i.state == GroupSendState.failed) i];
    groupSending[id]?.removeWhere(failed.contains);
    // A video message goes as its original again, and keeps its take once it went (D-213)
    for (final i in failed.where((i) => i.original)) {
      await sendGroupMedia(id, [i.path], original: true, onSent: i.onSent);
    }
    final rest = [for (final i in failed) if (!i.original) i.path];
    if (rest.isNotEmpty) await sendGroupMedia(id, rest);
  }

  /// Drops what failed from the progress line.
  void dismissGroupFailures(String id) {
    groupSending[id]?.removeWhere((i) => i.state == GroupSendState.failed);
    if (groupSending[id]?.isEmpty ?? false) groupSending.remove(id);
    // The photos that went are the album: its caption goes after them
    unawaited(_sendGroupCaption(id));
    safeNotify();
  }

  Future<void> _sendOne(String id, GroupSendItem item, {required bool original}) async {
    final smaller = SmallerMedia.instance;
    String path = item.path;
    String? copy;
    try {
      if (!original && smaller != null && isReducibleMedia(item.path)) {
        copy = await smaller.smallerCopy(item.path);
        // Smaller never sends more (a small HEIC re-encoded as JPEG can grow)
        if (_size(copy) >= _size(item.path) && _size(item.path) >= 0) {
          unawaited(smaller.discard(copy));
          copy = null;
        } else {
          path = copy;
        }
      }
      final preview = previewBytesFor(path);
      final described = await describeCameraFile(path);
      final sent = await daemon.groupSendFile(
        id,
        path,
        name: copy == null ? item.name : null,
        original: copy == null,
        width: described?.width,
        height: described?.height,
        durationMs: described?.durationMs,
        posterJpeg: (described?.bytes.isEmpty ?? true) ? null : described!.bytes,
      );
      item
        ..state = GroupSendState.sent
        ..fileId = sent.fileId;
      final fileId = sent.fileId;
      if (fileId != null) {
        final links = [
          for (final m in groupById(id)?.members ?? const <GroupMember>[])
            if (m.linkId != null) m.linkId!,
        ];
        // The owner's own file is the picked original even when a smaller copy went (as a one-to-one send keeps it)
        noteGroupFileSent(fileId, origin: item.path, previewBytes: preview, links: links);
        item.onSent?.call(item.path, fileId);
      }
    } on XControlException catch (e) {
      item
        ..state = GroupSendState.failed
        ..error = e;
    } on XClientException catch (e) {
      item
        ..state = GroupSendState.failed
        ..error = e;
    } on SmallerMediaException catch (e) {
      item
        ..state = GroupSendState.failed
        ..error = e;
    } finally {
      if (copy != null) unawaited(smaller?.discard(copy));
    }
  }

  static int _size(String p) {
    try {
      return File(p).lengthSync();
    } on FileSystemException {
      return -1;
    }
  }

  /// The photos and videos of a group (sent and received), newest first: the files of its file messages that this
  /// window knows, for the group's "Photos and videos" grid.
  List<FileInfo> groupMedia(String id) {
    final out = <FileInfo>[];
    for (final m in linesOf(id).reversed) {
      final ref = m.file;
      if (ref == null) continue;
      final f = files[ref.id];
      if (f == null) continue;
      final c = mediaClassOf(f);
      if (c.isPhoto || c == MediaClass.video) out.add(f);
    }
    return out;
  }

  /// Where the read marks are kept: set by the phone app; a computer keeps them next to `chat_prefs.json`.
  String? groupReadsPath;

  String? get _readsPath {
    if (groupReadsPath case final p?) return p;
    final p = chatPrefsStore?.path;
    if (p == null) return null;
    return '${File(p).parent.path}/group_reads.json';
  }

  void _loadReads() {
    if (_readsLoaded) return;
    _readsLoaded = true;
    final path = _readsPath;
    if (path == null) return;
    try {
      final j = json.decode(File(path).readAsStringSync());
      if (j is Map) {
        for (final e in j.entries) {
          if (e.key is String && e.value is String) _readUpTo['${e.key}'] = '${e.value}';
        }
      }
    } on Object {
      // No file yet, or a broken one: every group starts read on its first page
    }
  }

  void _saveReads() {
    final path = _readsPath;
    if (path == null) return;
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      final tmp = File('$path.tmp')..writeAsStringSync(json.encode(_readUpTo));
      tmp.renameSync(path);
    } on Object catch (e) {
      debugPrint('group_reads.json: $e');
    }
  }
}
