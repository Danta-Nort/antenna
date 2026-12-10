// SPDX-License-Identifier: AGPL-3.0-only
// Offline delivery through a mailbox server (x-control/7, CONTROL §36, D-144, D-162): messages for this node wait on
// the server, encrypted, while it is offline, and this node leaves its messages in its contacts' mailboxes while they
// are. One switch in Settings. A phone turns it on by itself with the default server, once, with the password the
// owner has typed (creating or unlocking the node) or one Face ID touch; a computer leaves it off until the owner
// turns it on. Turning on needs the password or a touch (the server learns this node's address and when it reads),
// turning off only the owner session. The window takes the state only from `mailbox_status` and `mailbox_set`.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'owner_auth.dart';

/// The default mailbox server (D-162): the one server the Settings switch turns on, the only place its address is
/// written in the app. It holds only encrypted blobs, deletes each on delivery and keeps none longer than 30 days
/// (D-160). Later it comes from the signed network configuration.
const defaultMailboxServer = 'https://sync.antennachat.com/';

mixin MailboxMixin on ChangeNotifier {
  XDaemon get daemon;

  /// One owner command with the password or one touch ([TouchIdMixin.ownerOp], D-131).
  Future<T> ownerOp<T>(OwnerAuth auth, Future<T> Function(XDaemon d, String password) op);

  /// Notify the window (no error after dispose).
  void safeNotify();

  /// The last known state (`null` until asked, or from a daemon before mailboxes).
  MailboxReply? mailbox;

  /// The daemon knows mailboxes (x-control/7 with `mailbox_status`).
  bool mailboxSupported = true;

  /// The phone (D-162): turn the mailbox on by itself, once, for a node where it was never set. Computers: `false`.
  bool mailboxOnByDefault = false;

  /// The mailbox was turned on or off here: the phone registers for wakes or drops them ([PushMixin]).
  Future<void> mailboxChanged({required bool enabled}) async {}

  /// The server the switch and the phone's default turn on: [defaultMailboxServer]; a live test points it at a local
  /// server.
  String mailboxServer = defaultMailboxServer;

  /// The phone's default is waiting for one touch: the node was unlocked without a password (Face ID), so the app has
  /// nothing to confirm `mailbox_set` with. The phone's home screen asks once.
  bool mailboxDefaultPending = false;

  /// The default was tried in this run (it does not ask twice).
  bool _mailboxDefaultTried = false;

  Future<void> refreshMailbox() async {
    try {
      mailbox = await daemon.mailboxStatus();
      mailboxSupported = true;
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand || e.code == XErrorCode.badRequest) mailboxSupported = false;
    } on XClientException {
      return;
    }
    safeNotify();
  }

  /// Turn on ([auth]: the password or one touch) or off. On, it keeps the servers this node already has (the owner may
  /// have chosen them with the CLI) and gives [mailboxServer] when it has none. Returns the daemon error or `null`.
  Future<Object?> setMailbox({required bool enabled, OwnerAuth? auth}) async {
    try {
      if (enabled) {
        if (auth == null) return const XProtocolException('turning the mailbox on needs the owner');
        final servers = (mailbox?.servers.isNotEmpty ?? false) ? null : [mailboxServer];
        mailbox = await ownerOp(auth, (d, pw) => d.mailboxSet(enabled: true, servers: servers, password: pw));
      } else {
        mailbox = await daemon.mailboxSet(enabled: false);
      }
      mailboxDefaultPending = false;
      safeNotify();
      unawaited(mailboxChanged(enabled: enabled));
      return null;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// The phone's default (D-162), right after the keys were unlocked: when the mailbox was never set on this node, turn
  /// it on with [mailboxServer]. [password] is the one the owner has typed (the PIN on a phone); without it (a Face
  /// ID unlock) it waits for the next PIN or password ([mailboxDefaultPending]): Face ID is asked once to open the app
  /// and never again by itself inside it (the owner, 2026-12-01; amends D-162). An owner who turned it off keeps it
  /// off: the stored servers say it was set.
  Future<void> mailboxDefaultOn({String? password}) async {
    if (!mailboxOnByDefault || _mailboxDefaultTried) return;
    await refreshMailbox();
    final st = mailbox;
    if (!mailboxSupported || st == null || !st.neverSet) return;
    if (password == null) {
      mailboxDefaultPending = true;
      safeNotify();
      return;
    }
    _mailboxDefaultTried = true;
    final err = await setMailbox(enabled: true, auth: PasswordAuth(password));
    // Not on: the next unlock tries again.
    if (err != null) _mailboxDefaultTried = false;
  }
}
