// SPDX-License-Identifier: AGPL-3.0-only
// "Typing" (x-control/9, CONTROL §52, D-231), as in every messenger: while the person types in a chat, the window
// tells the daemon (`typing on`), at most once per 5 s, and `off` when the field is cleared, the message is sent, the
// chat is left or nothing was typed for 6 s; the daemon sends a quiet frame only to a contact it shows its presence
// to whose node takes it. A contact's typing comes as the `typing` event and is shown under the name in the chat's
// header and in place of the last message in the chats list, until the event says off, the contact's message arrives
// or 15 s pass without a new one (the daemon turns it off then too; the window keeps its own timer so a lost event
// cannot leave it on). One-to-one chats only: a group shows nobody's typing yet.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';

/// The window asks the daemon again at most this often while the person keeps typing (the daemon's own limit).
const typingEvery = Duration(seconds: 5);

/// Nothing typed for this long: typing is off.
const typingIdle = Duration(seconds: 6);

/// A contact's typing goes off by itself this long after its last event.
const typingOffAfter = Duration(seconds: 15);

/// Whether this window tells [c] its owner types, by the presence rule the daemon applies (D-174): level 3 and up or
/// kept Close or Family, never Limited or Blocked, an accepted contact only. The daemon decides again; this only
/// spares it requests that would go nowhere.
bool typingAllowedFor(ContactInfo c) {
  if (c.state != ContactState.active) return false;
  return switch (c.closeness) {
    Closeness.blocked || Closeness.limited => false,
    Closeness.close || Closeness.family => true,
    _ => c.trust >= 3,
  };
}

class _Out {
  /// The contact was told "on" and not "off" since.
  bool on = false;

  /// Running while a new "on" would come too soon (within [typingEvery] of the last).
  Timer? gap;

  /// Ends typing when nothing is typed.
  Timer? idle;

  void cancel() {
    gap?.cancel();
    idle?.cancel();
    gap = null;
    idle = null;
  }
}

mixin TypingMixin on ChangeNotifier {
  XDaemon get daemon;
  void safeNotify();
  ContactInfo? contactById(String linkId);

  // A contact's typing, by link.
  final Map<String, Timer> _typingIn = {};

  /// The contact of [linkId] types now.
  bool typingOf(String linkId) => _typingIn.containsKey(linkId);

  /// The `typing` event.
  void onTypingEvent(TypingInfo t) {
    final id = t.linkId;
    if (id.isEmpty) return;
    _typingIn.remove(id)?.cancel();
    if (t.on) {
      _typingIn[id] = Timer(typingOffAfter, () {
        _typingIn.remove(id);
        safeNotify();
      });
    }
    safeNotify();
  }

  /// A message of the contact of [linkId] arrived: its typing is over.
  void typingMessageArrived(String linkId) {
    final t = _typingIn.remove(linkId);
    if (t == null) return;
    t.cancel();
    safeNotify();
  }

  // The owner's typing, by link.
  final Map<String, _Out> _typingOut = {};

  /// Links whose contact gets nothing now (the daemon said so): no more requests until the chat is left.
  final Set<String> _typingRefused = {};

  /// The daemon does not know `typing` (an older one): nothing is asked again.
  bool _typingUnknown = false;

  /// The composer of [linkId]'s chat holds [text] now (the person typed, pasted or cleared it).
  void composerTyping(String linkId, String text) {
    if (text.trim().isEmpty) {
      _typingStop(linkId);
      return;
    }
    if (_typingUnknown || _typingRefused.contains(linkId)) return;
    final c = contactById(linkId);
    if (c == null || !typingAllowedFor(c)) return;
    final o = _typingOut.putIfAbsent(linkId, _Out.new);
    o.idle?.cancel();
    o.idle = Timer(typingIdle, () => _typingStop(linkId));
    if (o.on && o.gap != null) return;
    o.on = true;
    o.gap = Timer(typingEvery, () => o.gap = null);
    unawaited(_typingSend(linkId, true));
  }

  /// The person sent the message, or left the chat: typing is off, and the chat may ask again next time.
  void composerTypingDone(String linkId, {bool left = false}) {
    _typingStop(linkId);
    if (left) _typingRefused.remove(linkId);
  }

  void _typingStop(String linkId) {
    final o = _typingOut.remove(linkId);
    if (o == null) return;
    o.cancel();
    if (o.on) unawaited(_typingSend(linkId, false));
  }

  Future<void> _typingSend(String linkId, bool on) async {
    final c = contactById(linkId);
    if (c == null) return;
    try {
      final r = await daemon.typing(c.label, on);
      if (r.refused) {
        _typingRefused.add(linkId);
        _typingOut.remove(linkId)?.cancel();
      }
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand || e.code == XErrorCode.notImplemented) _typingUnknown = true;
      debugPrint('typing: ${e.code}');
    } on XClientException catch (e) {
      debugPrint('typing: ${e.runtimeType}');
    }
  }

  /// Locked or signed out: nothing is known, nothing is sent.
  void clearTyping() {
    for (final t in _typingIn.values) {
      t.cancel();
    }
    _typingIn.clear();
    for (final o in _typingOut.values) {
      o.cancel();
    }
    _typingOut.clear();
    _typingRefused.clear();
    _typingUnknown = false;
  }
}
