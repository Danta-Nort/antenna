// SPDX-License-Identifier: AGPL-3.0-only
// Adding people as the best messengers do (x-control/9, CONTROL §41, docs/proposals/CONTACTS.md, D-171; experimental):
// this node's `@name`, adding someone by theirs, the "My QR code" and shared-link invites, the message requests that
// strangers' first messages wait in, and verifying a contact after the fact. The daemon decides and enforces all of it
// (who may write, what waits, what a scan proves); this state only asks and shows. Nothing here is offered to a daemon
// older than x-control/9 ([contactsSupported]): the window keeps the code flow there.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'owner_auth.dart';

/// Error codes of the contacts commands the screens explain in their own words (CONTROL §41). The directory's own
/// answers come through the daemon under these codes.
abstract final class ContactsErrorCode {
  /// `username_set`: someone else has this name.
  static const nameTaken = 'name_taken';

  /// `username_set`: the name was removed by someone less than 14 days ago and is held for them.
  static const nameHeld = 'name_held';

  /// `username_set`: the name breaks the rules (CONTACTS §7.1) or is reserved.
  static const nameInvalid = 'bad_name';

  /// `contact_add`: no such `@name` in the directory.
  static const nameUnknown = 'not_found';

  /// The directory could not be reached.
  static const directoryUnreachable = 'directory_unreachable';

  /// The server answered but runs no username directory: not a network problem.
  static const directoryNotServed = 'directory_not_served';

  /// A file, a call, an agent's message or the receiver's own message before a request was accepted.
  static const notAccepted = 'not_accepted';
}

mixin ContactRequestsMixin on ChangeNotifier {
  XDaemon get daemon;

  /// The control protocol version of the daemon (`hello_ok.proto`).
  int get daemonProto;

  /// One owner command with the password or one touch ([TouchIdMixin.ownerOp], D-131).
  Future<T> ownerOp<T>(OwnerAuth auth, Future<T> Function(XDaemon d, String password) op);

  /// Notify the window (no error after dispose).
  void safeNotify();

  /// Read `contacts` again.
  Future<void> refreshContacts();

  /// The daemon speaks x-control/9: `@name`, link and QR invites, message requests, verification after the fact.
  bool get contactsSupported => daemonProto >= contactsVersion;

  /// Message requests waiting for the owner, newest first (no message text).
  List<RequestInfo> requests = const [];

  /// More requests the daemon holds back while [requests] is full; they come in as the owner answers these.
  int heldRequests = 0;

  /// Contacts this node is adding that could not be reached yet and keep trying (`contacts.pending`): not links yet.
  List<PendingInfo> pendingContacts = const [];

  /// What was written to each pending contact (by its ID), oldest first: all of it waits until the contact pairs.
  final Map<String, List<HistoryItem>> pendingChats = {};

  /// This node's username; `null` until asked, or from a daemon without usernames.
  UsernameInfo? username;

  /// [username] came from the daemon at least once since the keys were unlocked.
  bool usernameLoaded = false;

  /// After an unlock or a resume, and on a `contact_request` event.
  Future<void> refreshRequests() async {
    if (!contactsSupported) return;
    try {
      final r = await daemon.requestsReply();
      requests = [...r.requests]..sort((a, b) => b.createdMs.compareTo(a.createdMs));
      heldRequests = r.held;
      safeNotify();
    } on XClientException catch (e) {
      debugPrint('requests: ${e.runtimeType}');
    }
  }

  Future<void> refreshUsername() async {
    if (!contactsSupported) return;
    try {
      username = await daemon.usernameGet();
      usernameLoaded = true;
      safeNotify();
    } on XClientException catch (e) {
      debugPrint('username_get: ${e.runtimeType}');
    }
  }

  /// The messages written to the pending contact [id] (`history {contact: id}`).
  Future<void> loadPendingChat(String id) async {
    try {
      final h = await daemon.history(id);
      pendingChats[id] = [...h.messages]..sort((a, b) => a.localMs.compareTo(b.localMs));
      safeNotify();
    } on XClientException catch (e) {
      debugPrint('pending history: ${e.runtimeType}');
    }
  }

  /// Write to the pending contact [id]: it waits (`sent {id: "", status: "waiting"}`) until the contact pairs and
  /// accepts. Returns the error or `null`.
  Future<Object?> sendToPending(String id, String text) async {
    final t = text.trim();
    if (t.isEmpty) return null;
    try {
      await daemon.send(id, t, wait: Duration.zero);
      await loadPendingChat(id);
      unawaited(refreshContacts());
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// Stop trying to reach the pending contact [id]; what was written to it goes. Returns the error or `null`.
  Future<Object?> cancelPending(String id) async {
    try {
      final r = await daemon.pendingCancel(id);
      pendingContacts = r.pending;
      pendingChats.remove(id);
      safeNotify();
      unawaited(refreshContacts());
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// The waiting messages of request [id], read only when the owner opens it.
  Future<List<RequestMessage>> openRequest(String id) => daemon.requestOpen(id);

  /// Accept request [id] at level [trust]; returns the error or `null`. The new contact is in `contacts` then, and
  /// [onLinked] gets its link ID when the daemon's reply names it.
  Future<Object?> acceptRequest(String id,
      {required int trust, required OwnerAuth auth, void Function(String linkId)? onLinked}) async {
    try {
      final r = await ownerOp(auth, (d, pw) => d.requestAccept(id, trust: trust, password: pw));
      final linkId = switch (r) {
        LinkedReply(:final linkId) => linkId,
        ContactsReply(:final contacts) when contacts.length == 1 => contacts.single.linkId,
        _ => '',
      };
      if (linkId.isNotEmpty) onLinked?.call(linkId);
      requests = [for (final r in requests) if (r.id != id) r];
      safeNotify();
      await refreshContacts();
      unawaited(refreshRequests());
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// Decline: deleted here, nothing is sent to the sender. Returns the error or `null`.
  Future<Object?> declineRequest(String id) => _dropRequest(id, () => daemon.requestDecline(id));

  /// Block: as decline, and the sender's proven `@name` is refused from now on. Returns the error or `null`.
  Future<Object?> blockRequest(String id) => _dropRequest(id, () => daemon.requestBlock(id));

  Future<Object?> _dropRequest(String id, Future<Reply> Function() op) async {
    try {
      final r = await op();
      requests = r is RequestsReply ? r.requests : [for (final x in requests) if (x.id != id) x];
      if (r is RequestsReply) heldRequests = r.held;
      // A held request that comes in now that there is room arrives as a `contact_request` event
      safeNotify();
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// The daemon answered a username change with [u] (the directory took it): what keeps the profile's @name follows.
  @protected
  void usernameChanged(UsernameInfo u) {}

  /// Take, change or show again the username [name]; returns the error or `null`.
  Future<Object?> setUsername(String name) => _username(() => daemon.usernameSet(name), tried: name);

  /// Take the name out of the directory and keep it here; returns the error or `null`.
  Future<Object?> hideUsername() => _username(daemon.usernameHide);

  /// Remove the name (held for this node for 14 days); returns the error or `null`.
  Future<Object?> removeUsername() => _username(daemon.usernameRemove);

  /// Show the owner's name and picture with the `@name`, or not (D-207); returns the error or `null`. The daemon keeps
  /// the choice even when the directory cannot be reached (it tries again by itself), so the name is read again after
  /// an error and the switch shows the choice as kept.
  Future<Object?> setUsernameProfile(bool shared) => _username(() => daemon.usernameProfile(shared: shared));

  /// After an error the core's name is read again, so no screen keeps showing a name the core no longer has: the core
  /// keeps a new name it could not publish ([UsernameInfo.pending]) and keeps the old one only on a refusal. A kept
  /// [tried] name is this node's change like any other.
  Future<Object?> _username(Future<UsernameInfo> Function() op, {String? tried}) async {
    try {
      username = await op();
      usernameLoaded = true;
      usernameChanged(username!);
      safeNotify();
      return null;
    } on XClientException catch (e) {
      try {
        final u = await daemon.usernameGet();
        username = u;
        usernameLoaded = true;
        if (tried != null && u.name?.toLowerCase() == tried.toLowerCase()) usernameChanged(u);
        safeNotify();
      } on XClientException catch (again) {
        debugPrint('username_get after an error: ${again.runtimeType}');
      }
      return e;
    }
  }

  /// Who `@name` [name] is before adding them (D-204): the person already here, or whether the directory has the name;
  /// or the error (an older daemon's `bad_request` included: the caller then shows nothing and adds as before).
  Future<(UsernameLookup?, Object?)> lookupUsername(String name) async {
    try {
      return (await daemon.usernameLookup(name), null);
    } on XClientException catch (e) {
      return (null, e);
    }
  }

  /// What the directory says about proven `@name`s (D-207), asked once per name while unlocked.
  final Map<String, UsernameLookup> _profiles = {};
  final Set<String> _profilesAsked = {};

  /// The directory's answer for [username] (a message request's proven `@name`): its owner's own name, kind and
  /// picture, as Find by @name shows them before adding, and the contact when they are here already. `null` until it
  /// comes, for a name the directory does not have, and from a daemon without lookups. The first ask starts the
  /// lookup; its answer notifies, so the request shows the picture as soon as it is known.
  UsernameLookup? directoryProfile(String username) {
    final name = username.toLowerCase();
    if (_profilesAsked.add(name)) unawaited(_lookupProfile(name));
    return _profiles[name];
  }

  Future<void> _lookupProfile(String name) async {
    final (hit, _) = await lookupUsername(name);
    if (hit == null || !hit.found) return;
    _profiles[name] = hit;
    safeNotify();
  }

  /// Add the owner of `@name` [name] at level [trust]: the new contact ([LinkedReply]: a request is on its way to them)
  /// or a pending one ([PendingReply]: not reachable yet; the node keeps trying), or the error. [myName]: the name they
  /// see in the request.
  Future<(Reply?, Object?)> addByUsername(String name,
      {required int trust, required OwnerAuth auth, String? label, String? myName}) async {
    try {
      final r = await ownerOp(
          auth, (d, pw) => d.contactAdd(name, trust: trust, password: pw, label: label, name: myName));
      await refreshContacts();
      return (r, null);
    } on XClientException catch (e) {
      return (null, e);
    }
  }

  /// A new invite of [kind] (a 7-day link to share, or the 10-minute "My QR code"), or the error. A `qr` invite asks
  /// for the short code too (PROTOCOL §29.9); a daemon from before it refuses the field, and the invite is made
  /// without it (the whole link is drawn then). [group]: a group this node is the sequencer of; the person is invited
  /// to it once their request is accepted (D-197).
  Future<(InviteInfo?, Object?)> createInvite(String kind, {required OwnerAuth auth, int trust = 2, String? group}) async {
    final ttl = kind == InviteKind.qr ? qrInviteTtl : linkInviteTtl;
    Future<InviteInfo> make(bool short) => ownerOp(
        auth, (d, pw) => d.inviteOfKind(kind, trust: trust, ttl: ttl, password: pw, short: short, group: group));
    try {
      try {
        return (await make(kind == InviteKind.qr), null);
      } on XControlException catch (e) {
        if (kind != InviteKind.qr || e.code != XErrorCode.badRequest || !e.message.contains('unknown field')) rethrow;
        return (await make(false), null);
      }
    } on XClientException catch (e) {
      return (null, e);
    }
  }

  /// The security code of the contact on [linkId].
  Future<VerifyCodeReply> verifyCode(String linkId) => daemon.verifyCode(linkId);

  /// Mark the contact on [linkId] verified on this side: the owner compared the code ([VerifyHow.code]), or scanned the
  /// other side's verify QR ([VerifyHow.qr] with its text, which the daemon checks). Returns the error or `null`.
  Future<Object?> markVerified(String linkId, {required String how, String? value}) async {
    try {
      await daemon.verifyMark(linkId, how: how, value: value);
      await refreshContacts();
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// The subscription's contacts events.
  void onContactsEvent(XEvent e) {
    switch (e) {
      case ContactRequestEvent():
        unawaited(refreshRequests());
      case ContactAcceptedEvent() || ContactStateEvent():
        unawaited(refreshContacts());
        // A request's texts reached the server (D-190): an open pending chat shows the tick
        for (final id in pendingChats.keys.toList()) {
          unawaited(loadPendingChat(id));
        }
      default:
        break;
    }
  }

  /// Locked or signed out: nothing of the owner's stays on screen.
  void clearContactRequests() {
    requests = const [];
    heldRequests = 0;
    pendingContacts = const [];
    pendingChats.clear();
    username = null;
    usernameLoaded = false;
    _profiles.clear();
    _profilesAsked.clear();
  }
}
