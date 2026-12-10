// SPDX-License-Identifier: AGPL-3.0-only
// Reactions (x-control/9, CONTROL §47) on any [XDaemon]: a typed call over `call`, so the socket client, the phone's
// embedded core and the test daemons share one implementation.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

extension ReactionCommands on XDaemon {
  /// The owner's reaction under message [id] of [contact] ([emoji] `null` takes it back): what is under it now.
  Future<ReactionsInfo> react(String contact, String id, String? emoji) async {
    final r = await call(ReactRequest(contact: contact, id: id, emoji: emoji));
    if (r is ReactionsReply) return r.info;
    throw XProtocolException('expected reactions, got ${r.runtimeType}');
  }
}
