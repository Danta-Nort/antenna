// SPDX-License-Identifier: AGPL-3.0-only
// Message actions (x-control/9 additions, CONTROL §49, D-215) on any [XDaemon]: typed calls over `call`, so the socket
// client, the phone's embedded core and the test daemons share one implementation.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

/// Where a message is: a chat with a contact (its link ID or label) or a group (hex).
typedef MessageChat = ({String? contact, String? group});

extension MessageActionCommands on XDaemon {
  /// Edit the owner's own text [id] in [chat] to [text].
  Future<MessageChanged> messageEdit(MessageChat chat, String id, String text) async =>
      _changed(await call(MessageEditRequest(contact: chat.contact, group: chat.group, id: id, text: text)));

  /// Delete message [id] in [chat] for this device, or for [everyone].
  Future<MessageChanged> messageDelete(MessageChat chat, String id, {required bool everyone}) async =>
      _changed(await call(MessageDeleteRequest(contact: chat.contact, group: chat.group, id: id, everyone: everyone)));

  /// Forward message [id] of [chat] to [to]: the new message.
  Future<ForwardedReply> forwardMessage(MessageChat chat, String id, MessageChat to) async {
    final r = await call(ForwardRequest(
        contact: chat.contact, group: chat.group, id: id, toContact: to.contact, toGroup: to.group));
    if (r is ForwardedReply) return r;
    throw XProtocolException('expected forwarded, got ${r.runtimeType}');
  }

  MessageChanged _changed(Reply r) {
    if (r is MessageChangedReply) return r.info;
    throw XProtocolException('expected message_changed, got ${r.runtimeType}');
  }
}
