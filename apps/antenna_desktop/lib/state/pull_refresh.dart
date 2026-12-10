// SPDX-License-Identifier: AGPL-3.0-only
// Pull to refresh on the phone (Chats, Settings, a contact): everything the screens show is read again from the core
// (the chats and contacts, message requests, the @name, offline delivery, pictures, groups, the read receipts switch),
// and a name the core keeps unconfirmed is published again. Every part catches its own errors and shows them as it
// always does; the whole run is bounded, so the spinner always ends.

import 'dart:async';

import '../protocol/x_control.dart';
import 'username_sync.dart';

/// The longest a pull waits for the core before the spinner ends (what has not come by then arrives on its own).
const pullRefreshLimit = Duration(seconds: 20);

mixin PullRefreshMixin on UsernameSyncMixin {
  /// Ask the daemon for the chats; `false` when it has none to give.
  Future<bool> refreshChats({String? linkId});

  /// Offline delivery's state.
  Future<void> refreshMailbox();

  /// The profile pictures.
  Future<bool> refreshPictures();

  /// The groups.
  Future<void> refreshGroups();

  /// The read receipts switch.
  Future<void> refreshReadReceipts();

  /// An error the core gave: the window shows it as it shows any other.
  void daemonFailed(Object e);

  Future<void>? _pull;

  /// One pull at a time: a second pull while one runs waits for the same run.
  Future<void> refreshAll() => _pull ??= _refreshAll().whenComplete(() => _pull = null);

  Future<void> _refreshAll() async {
    try {
      await Future.wait([
        refreshContacts(),
        refreshChats(),
        refreshRequests(),
        refreshUsername(),
        refreshMailbox(),
        refreshPictures(),
        refreshGroups(),
        refreshReadReceipts(),
      ]).timeout(pullRefreshLimit);
      await republishPendingUsername().timeout(pullRefreshLimit);
    } on TimeoutException {
      return;
    } on XClientException catch (e) {
      daemonFailed(e);
    }
  }
}
