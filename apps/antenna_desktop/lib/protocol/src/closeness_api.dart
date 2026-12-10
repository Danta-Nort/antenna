// SPDX-License-Identifier: AGPL-3.0-only
// Closeness and the wake signal (x-control/9, CONTROL §42; experimental) on any [XDaemon]: typed calls over `call`, so
// the socket client, the phone's embedded core and the test daemons share one implementation.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

T _as<T extends Reply>(Reply r) {
  if (r is T) return r;
  throw XProtocolException('expected ${T.toString()}, got ${r.runtimeType}');
}

extension ClosenessCommands on XDaemon {
  /// Keep [contact] at [level]: the contact as the daemon now reports it, or `null` when the reply did not list it
  /// (the window reads `contacts` again then).
  Future<ContactInfo?> closenessSet(String contact, String level) async {
    final r = await call(ClosenessSetRequest(contact: contact, level: level));
    if (r is ContactsReply) {
      return r.contacts.where((c) => c.linkId == contact || c.label == contact).firstOrNull ??
          (r.contacts.length == 1 ? r.contacts.single : null);
    }
    return null;
  }

  Future<RingStateReply> ringSend(String contact, String kind) async =>
      _as<RingStateReply>(await call(RingSendRequest(contact: contact, kind: kind)));

  Future<RingStateReply> ringAnswer(String contact, {required String id, required String answer}) async =>
      _as<RingStateReply>(await call(RingAnswerRequest(contact: contact, id: id, answer: answer)));

  Future<RingStateReply> ringState(String contact) async =>
      _as<RingStateReply>(await call(RingStateRequest(contact)));
}
