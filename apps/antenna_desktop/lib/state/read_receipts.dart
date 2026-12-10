// SPDX-License-Identifier: AGPL-3.0-only
// The owner's one "Read receipts" switch for chats and groups, mutual as Signal's and WhatsApp's: off, this node sends
// no read receipts and shows nobody's. The daemon keeps the switch and does both; the window only shows it. The
// window keeps telling the daemon what the opened chat shows (`mark_read` with `seen`, `group_read`): the daemon
// decides whether anything goes. A daemon from before the switch answers `unknown_command`: the switch is hidden.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';

mixin ReadReceiptsMixin on ChangeNotifier {
  XDaemon get daemon;
  void safeNotify();

  /// Where the switch stands; `null` while not known, and for a daemon without it (the switch is not shown).
  bool? readReceipts;

  /// Asks the daemon where the switch stands.
  Future<void> refreshReadReceipts() async {
    try {
      readReceipts = await daemon.readReceipts();
    } on XControlException catch (e) {
      // An older daemon has no switch; anything else leaves what was known
      if (e.code == XErrorCode.unknownCommand || e.code == XErrorCode.notImplemented) readReceipts = null;
      debugPrint('read_receipts: ${e.code}');
    } on XClientException catch (e) {
      debugPrint('read_receipts: ${e.runtimeType}');
    }
    safeNotify();
  }

  /// Turns read receipts on or off. Shown at once; the daemon's answer is what stays. Returns the error, if any.
  Future<Object?> setReadReceipts(bool enabled) async {
    final before = readReceipts;
    readReceipts = enabled;
    safeNotify();
    try {
      readReceipts = await daemon.readReceiptsSet(enabled);
      return null;
    } on XClientException catch (e) {
      readReceipts = before;
      return e;
    } finally {
      safeNotify();
    }
  }

  /// The `read_receipts` event: another window or the phone turned it.
  void onReadReceiptsEvent(bool enabled) {
    if (readReceipts == enabled) return;
    readReceipts = enabled;
    safeNotify();
  }

  /// Locked or signed out: nothing is known any more.
  void clearReadReceipts() => readReceipts = null;
}
