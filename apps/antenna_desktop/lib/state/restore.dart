// SPDX-License-Identifier: AGPL-3.0-only
// A contact's device asks to restore the history it lost (CONTROL §12, D-164 amended 2026-12-07): its daemon holds
// everything back until the owner answers in the contact's chat. This state shows what the daemon says (the request
// on the contact, the `restore` event) and sends the owner's answer. The daemon enforces the rule; the window only
// asks. No text lives here.

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';

mixin RestoreMixin on ChangeNotifier {
  XDaemon get daemon;

  /// Notify the window (no error after dispose).
  void safeNotify();

  List<ContactInfo> get contacts;
  set contacts(List<ContactInfo> value);

  /// The contacts whose request is being answered (the card's buttons wait).
  final restoreBusy = <String>{};

  void _setRestore(String linkId, RestoreRequest? request) {
    final i = contacts.indexWhere((c) => c.linkId == linkId);
    if (i < 0) return;
    contacts = [...contacts]..[i] = contacts[i].copyWith(restore: (request: request));
  }

  /// The `restore` event: a request came, grew, or went.
  void onRestoreEvent(RestoreEvent e) {
    _setRestore(e.linkId, e.request);
    safeNotify();
  }

  /// The owner's answer to the request of the contact on [linkId]. Returns the error, if any; the card stays then.
  Future<Object?> answerRestore(String linkId, {required bool allow}) async {
    if (!restoreBusy.add(linkId)) return null;
    safeNotify();
    try {
      await daemon.restoreAnswer(linkId, allow: allow);
      _setRestore(linkId, null);
      return null;
    } on XClientException catch (e) {
      return e;
    } finally {
      restoreBusy.remove(linkId);
      safeNotify();
    }
  }
}
