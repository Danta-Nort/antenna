// SPDX-License-Identifier: AGPL-3.0-only
// A message found by search (CONTROL §45), shown in its chat: the chat is selected, older pages are loaded until the
// message is among them (at most [revealPages]), and it becomes the chat's focus, which the chat view scrolls to and
// tints for a moment, as Signal's search does.

import 'package:flutter/foundation.dart';

import 'app_model.dart' show ChatThread;
import 'threads.dart' show ThreadKey;

/// The most older pages loaded to reach a found message (50 messages each, `AppModel.pageSize`).
const revealPages = 40;

mixin RevealMixin on ChangeNotifier {
  Future<void> select(String linkId, {ThreadKey? chat});
  Map<String, ChatThread> get chats;
  Future<void> loadHistory(String linkId, {bool older = false, bool reset = false});
  void safeNotify();

  /// The message the open chat shows and tints now (a search result), until [clearFocus].
  String? focusMessageId;

  /// Opens [linkId]'s chat at message [id]. Returns whether the message is in the loaded history.
  Future<bool> revealMessage(String linkId, String id) async {
    await select(linkId);
    for (var i = 0; i < revealPages; i++) {
      final t = chats[linkId];
      if (t != null && t.byId(id) != null) break;
      if (t == null) {
        await loadHistory(linkId);
        continue;
      }
      if (t.reachedStart || t.nextBefore == null) break;
      await loadHistory(linkId, older: true);
    }
    final found = chats[linkId]?.byId(id) != null;
    focusMessageId = found ? id : null;
    safeNotify();
    return found;
  }

  /// The chat showed [id]: the tint goes.
  void clearFocus(String id) {
    if (focusMessageId != id) return;
    focusMessageId = null;
    safeNotify();
  }
}
