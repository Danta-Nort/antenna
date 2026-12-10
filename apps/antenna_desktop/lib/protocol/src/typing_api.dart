// SPDX-License-Identifier: AGPL-3.0-only
// "Typing" (x-control/9, CONTROL §52) on any [XDaemon]: a typed call over `call`, so the socket client, the phone's
// embedded core and the test daemons share one implementation.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

extension TypingCommands on XDaemon {
  /// The owner types to [contact] ([on]) or stopped: what became of it.
  Future<TypingInfo> typing(String contact, bool on) async {
    final r = await call(TypingRequest(contact: contact, on: on));
    if (r is TypingReply) return r.info;
    throw XProtocolException('expected typing, got ${r.runtimeType}');
  }
}
