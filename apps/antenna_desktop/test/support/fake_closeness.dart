// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's closeness and wake signal (x-control/9, CONTROL §42): `closeness_set` keeps the level on the
// contact, `ring_send` answers `ring_state` or the refusal the test set, `ring_answer` records the answer, and
// `ring_state` gives what the test put in [ringStateOf]. The rules themselves (who rings, the limits, what a level
// hides) are the receiving daemon's and are checked by its live tests; this only plays the contract.

import 'package:antenna_desktop/protocol/x_control.dart';

mixin FakeCloseness {
  List<String> get calls;
  List<ContactInfo> get contactList;
  set contactList(List<ContactInfo> v);

  /// Every closeness request, in order, as the window sent it.
  final closenessRequests = <ClosenessRequest>[];

  /// What `ring_state` answers per link ID (and `ring_send`, `ring_answer` after their work).
  final ringStateOf = <String, RingStateReply>{};

  /// The next `ring_send` raises this instead of answering.
  XControlException? ringRefusal;

  /// The next `closeness_set` raises this.
  XControlException? closenessRefusal;

  ContactInfo _contact(String id) => contactList.firstWhere((c) => c.linkId == id || c.label == id,
      orElse: () => throw const XControlException(XErrorCode.notFound, 'no such contact'));

  RingStateReply _state(ContactInfo c) =>
      ringStateOf[c.linkId] ??
      RingStateReply(contact: c.label, linkId: c.linkId, closeness: c.closeness, mayRing: c.mayRing);

  Reply closenessCall(ClosenessRequest r) {
    closenessRequests.add(r);
    switch (r) {
      case ClosenessSetRequest(:final contact, :final level):
        if (closenessRefusal case final e?) {
          closenessRefusal = null;
          throw e;
        }
        if (!Closeness.all.contains(level)) throw const XControlException(XErrorCode.badRequest, 'unknown level');
        final c = _contact(contact);
        final updated = c.copyWith(closeness: level);
        contactList = [for (final x in contactList) x.linkId == c.linkId ? updated : x];
        return ContactsReply([updated]);
      case RingSendRequest(:final contact):
        final c = _contact(contact);
        if (ringRefusal case final e?) {
          ringRefusal = null;
          throw e;
        }
        return _state(c);
      case RingAnswerRequest(:final contact, :final id):
        final c = _contact(contact);
        final s = _state(c);
        final left = RingStateReply(
            contact: s.contact,
            linkId: s.linkId,
            closeness: s.closeness,
            mayRing: s.mayRing,
            nextWakeMs: s.nextWakeMs,
            nextSosMs: s.nextSosMs,
            ringing: [for (final x in s.ringing) if (x.id != id) x]);
        ringStateOf[c.linkId] = left;
        return left;
      case RingStateRequest(:final contact):
        return _state(_contact(contact));
    }
  }
}
