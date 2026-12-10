// SPDX-License-Identifier: AGPL-3.0-only
// Contacts (x-control/9, CONTROL §41, docs/proposals/CONTACTS.md §10; experimental) on any [XDaemon]: typed calls over
// `call`, so the socket client, the phone's embedded core and the test daemons share one implementation. Invites of a
// kind and joins after a scan go through the existing `invite` and `join` (requests.dart).

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

T _as<T extends Reply>(Reply r) {
  if (r is T) return r;
  throw XProtocolException('expected ${T.toString()}, got ${r.runtimeType}');
}

extension ContactsCommands on XDaemon {
  /// The owner's own name (CONTROL §44); the daemon answers `profile_name`.
  Future<void> profileNameSet(String name) async => await call(ProfileNameSetRequest(name));

  Future<UsernameInfo> usernameGet() async => _as<UsernameReply>(await call(const UsernameGetRequest())).info;

  Future<UsernameInfo> usernameSet(String name) async => _as<UsernameReply>(await call(UsernameSetRequest(name))).info;

  /// Send an error report to Support (D-183); the reply carries nothing to keep.
  Future<void> supportDiag(Json report) async {
    await call(SupportDiagRequest(report));
  }

  /// Who `@`[username] is before adding them (D-204).
  Future<UsernameLookup> usernameLookup(String username) async =>
      _as<UsernameLookupReply>(await call(UsernameLookupRequest(username))).info;

  /// Show the owner's name and picture with the `@name`, or not (D-207).
  Future<UsernameInfo> usernameProfile({required bool shared}) async =>
      _as<UsernameReply>(await call(UsernameProfileRequest(shared: shared))).info;

  Future<UsernameInfo> usernameHide() async => _as<UsernameReply>(await call(const UsernameHideRequest())).info;

  Future<UsernameInfo> usernameRemove() async => _as<UsernameReply>(await call(const UsernameRemoveRequest())).info;

  /// Allow or decline [contact]'s request to restore the history its device lost (D-164 amended 2026-12-07).
  Future<RestoreReply> restoreAnswer(String contact, {required bool allow}) async =>
      _as<RestoreReply>(await call(RestoreAnswerRequest(contact: contact, allow: allow)));

  /// Add by `@name`: the new contact ([LinkedReply], `requested`) or a pending one ([PendingReply]: the other side is
  /// not reachable yet). [name]: what the other side sees in the request.
  Future<Reply> contactAdd(String username,
      {required int trust, required String password, String? label, String? name}) async {
    final r = await call(ContactAddRequest(username: username, trust: trust, label: label, name: name, password: password));
    if (r is LinkedReply || r is PendingReply) return r;
    throw XProtocolException('expected linked or pending, got ${r.runtimeType}');
  }

  /// `contacts` with its x-control/9 `pending` list (the plain `contacts()` keeps only the links).
  Future<ContactsReply> contactsWithPending() async => _as<ContactsReply>(await call(const ContactsRequest()));

  /// An invite of [kind] held by the daemon, not followed by this connection: its link to show or share.
  /// [short]: a `qr` invite also as a short QR code (PROTOCOL §29.9). [group]: a group whose sequencer this node is; the
  /// contact is invited to it once accepted (D-197).
  Future<InviteInfo> inviteOfKind(String kind,
          {required int trust,
          required Duration ttl,
          required String password,
          String? label,
          bool short = false,
          String? group}) async =>
      _as<InviteCreatedReply>(await call(InviteRequest(
              trust: trust,
              ttlSecs: ttl.inSeconds,
              label: label,
              password: password,
              follow: false,
              kind: kind,
              short: short,
              group: group)))
          .invite;

  /// Stop a pending contact: the contacts that remain, with the pending list.
  Future<ContactsReply> pendingCancel(String id) async => _as<ContactsReply>(await call(PendingCancelRequest(id)));

  Future<List<RequestInfo>> requests() async => (await requestsReply()).requests;

  /// The requests and how many more are held back ([RequestsReply.held]).
  Future<RequestsReply> requestsReply() async => _as<RequestsReply>(await call(const RequestsRequest()));

  Future<List<RequestMessage>> requestOpen(String id) async =>
      _as<RequestMessagesReply>(await call(RequestOpenRequest(id))).messages;

  /// Accept: the reply is the contact (the daemon may answer with the link or the updated contacts; any reply is
  /// success, and the window reads `contacts` again).
  Future<Reply> requestAccept(String id, {required int trust, required String password}) =>
      call(RequestAcceptRequest(id: id, trust: trust, password: password));

  Future<Reply> requestDecline(String id) => call(RequestDeclineRequest(id));

  Future<Reply> requestBlock(String id) => call(RequestBlockRequest(id));

  Future<VerifyCodeReply> verifyCode(String contact) async =>
      _as<VerifyCodeReply>(await call(VerifyCodeRequest(contact)));

  Future<Reply> verifyMark(String contact, {required String how, String? value}) =>
      call(VerifyMarkRequest(contact: contact, how: how, value: value));

  /// The read receipts switch (one for chats and groups); an older daemon throws `unknown_command`.
  Future<bool> readReceipts() async => _as<ReadReceiptsReply>(await call(const ReadReceiptsRequest())).enabled;

  /// Turns read receipts on or off; the daemon answers with where the switch stands now.
  Future<bool> readReceiptsSet(bool enabled) async =>
      _as<ReadReceiptsReply>(await call(ReadReceiptsSetRequest(enabled))).enabled;
}
