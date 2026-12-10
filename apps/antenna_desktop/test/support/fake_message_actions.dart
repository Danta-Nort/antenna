// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's message actions (x-control/9 additions, CONTROL §49): `message_edit` and `message_delete` change
// the history or the group's lines it serves and answer `message_changed`; `forward` adds the message, marked
// forwarded, to the chat or group it goes to; a send with `reply_to` carries the quote. The rules themselves (only
// the author, 24 hours, the contact's feature) are the daemon's and are checked by its live tests; this plays the
// contract, and a test can set a refusal. A file is forwarded from the daemon's own copy whether or not it was saved,
// once its check passed it clean (D-216): one still arriving or unchecked answers `file_not_ready`, one held or not
// clean `file_held`.

import 'package:antenna_desktop/protocol/x_control.dart';

mixin FakeMessageActions {
  Map<String, List<HistoryItem>> get historyMap;
  Map<String, List<GroupMessage>> get groupLinesMap;
  List<ContactInfo> get contactList;
  Map<String, FileInfo> get fileMap;

  /// Every message action, in order, as the window sent it.
  final messageActionRequests = <MessageActionRequest>[];

  /// The next message action raises this instead of answering.
  XControlException? messageActionRefusal;

  /// A daemon from before message actions: every one is an unknown command.
  bool messageActionsUnknown = false;

  int _fwd = 0;

  String _link(String contact) =>
      contactList.where((c) => c.linkId == contact || c.label == contact).firstOrNull?.linkId ?? contact;

  /// The quote of message [id] of [linkId] as the daemon describes it.
  ReplyView quoteOf(String linkId, String id) {
    final m = historyMap[linkId]?.where((x) => x.id == id).firstOrNull;
    return ReplyView(id: id, snippet: m?.text ?? '', own: m?.outgoing ?? false, found: m != null);
  }

  Reply messageActionCall(MessageActionRequest r) {
    messageActionRequests.add(r);
    if (messageActionsUnknown) throw XControlException(XErrorCode.unknownCommand, 'unknown variant `${r.cmd}`');
    if (messageActionRefusal case final e?) {
      messageActionRefusal = null;
      throw e;
    }
    switch (r) {
      case MessageEditRequest(:final contact, :final group, :final id, :final text):
        if (group != null) {
          _groupChange(group, id, (m) => m.withEdit(text, 1));
          return MessageChangedReply(MessageChanged(id: id, group: group, text: text, editedMs: 1));
        }
        final link = _link(contact!);
        _historyChange(link, id, (m) => _item(m, text: text, editedMs: 1));
        return MessageChangedReply(MessageChanged(id: id, contact: contact, linkId: link, text: text, editedMs: 1));
      case MessageDeleteRequest(:final contact, :final group, :final id, :final everyone):
        if (group != null) {
          final list = groupLinesMap[group];
          if (list == null || !list.any((x) => x.id == id)) {
            throw const XControlException(XErrorCode.notFound, 'no such message');
          }
          if (everyone) {
            _groupChange(group, id, (m) => m.asDeleted());
          } else {
            list.removeWhere((x) => x.id == id);
          }
          return MessageChangedReply(MessageChanged(id: id, group: group, deleted: everyone, hidden: !everyone));
        }
        final link = _link(contact!);
        if (everyone) {
          _historyChange(link, id, (m) => _item(m, text: '', deleted: true));
        } else {
          final list = historyMap[link];
          if (list == null || !list.any((x) => x.id == id)) {
            throw const XControlException(XErrorCode.notFound, 'no such message');
          }
          list.removeWhere((x) => x.id == id);
        }
        return MessageChangedReply(
            MessageChanged(id: id, contact: contact, linkId: link, deleted: everyone, hidden: !everyone));
      case ForwardRequest(:final contact, :final group, :final id, :final toContact, :final toGroup):
        final file = fileMap.values.where((f) => f.messageId == id).firstOrNull;
        if (file != null) return _forwardFile(file, toContact: toContact, toGroup: toGroup);
        final text = group != null
            ? groupLinesMap[group]?.where((x) => x.id == id).firstOrNull?.text
            : historyMap[_link(contact!)]?.where((x) => x.id == id).firstOrNull?.text;
        if (text == null) throw const XControlException(XErrorCode.notFound, 'no such message');
        final newId = 'fd${(++_fwd).toRadixString(16).padLeft(62, '0')}';
        if (toGroup != null) {
          groupLinesMap.putIfAbsent(toGroup, () => []).add(GroupMessage(
              id: newId, author: '0' * 64, own: true, ts: 0, kind: 'text', text: text, forwarded: true));
          return ForwardedReply(id: newId, group: toGroup);
        }
        final link = _link(toContact!);
        final h = historyMap.putIfAbsent(link, () => []);
        h.add(HistoryItem(
          seq: 9000 + _fwd,
          id: newId,
          direction: 'out',
          kind: 'text',
          text: text,
          ts: 0,
          localMs: 0,
          lamport: h.length + 1,
          status: 'delivered',
          forwarded: true,
        ));
        return ForwardedReply(id: newId, contact: toContact);
    }
  }

  /// The files forwarded, by the new message's ID: the original's record.
  final forwardedFiles = <String, FileInfo>{};

  /// A file forwarded from what the daemon keeps (D-216): a saved one, a sent one, or a received one its check passed
  /// clean and nothing holds; anything else is refused with its reason.
  Reply _forwardFile(FileInfo f, {String? toContact, String? toGroup}) {
    if (f.incoming && f.state != 'accepted') {
      if (f.state != 'checked') throw const XControlException(XErrorCode.fileNotReady, 'not checked yet');
      if (f.verdict != 'clean' || f.held != null) {
        throw const XControlException(XErrorCode.fileHeld, 'the check did not pass this file');
      }
    }
    final newId = 'fd${(++_fwd).toRadixString(16).padLeft(62, '0')}';
    forwardedFiles[newId] = f;
    if (toGroup != null) {
      groupLinesMap.putIfAbsent(toGroup, () => []).add(GroupMessage(
          id: newId, author: '0' * 64, own: true, ts: 0, kind: 'file', fileName: f.name, forwarded: true));
      return ForwardedReply(id: newId, group: toGroup);
    }
    final link = _link(toContact!);
    final h = historyMap.putIfAbsent(link, () => []);
    h.add(HistoryItem(
      seq: 9000 + _fwd,
      id: newId,
      direction: 'out',
      kind: 'file',
      text: f.name,
      ts: 0,
      localMs: 0,
      lamport: h.length + 1,
      status: 'delivered',
      forwarded: true,
    ));
    return ForwardedReply(id: newId, contact: toContact);
  }

  void _historyChange(String link, String id, HistoryItem Function(HistoryItem) f) {
    final list = historyMap[link];
    final i = list?.indexWhere((x) => x.id == id) ?? -1;
    if (list == null || i < 0) throw const XControlException(XErrorCode.notFound, 'no such message');
    list[i] = f(list[i]);
  }

  void _groupChange(String group, String id, GroupMessage Function(GroupMessage) f) {
    final list = groupLinesMap[group];
    final i = list?.indexWhere((x) => x.id == id) ?? -1;
    if (list == null || i < 0) throw const XControlException(XErrorCode.notFound, 'no such message');
    list[i] = f(list[i]);
  }
}

/// [m] with another text, an edit time or deleted.
HistoryItem _item(HistoryItem m, {String? text, int? editedMs, bool? deleted}) => HistoryItem(
      seq: m.seq,
      id: m.id,
      direction: m.direction,
      kind: m.kind,
      text: text ?? m.text,
      ts: m.ts,
      localMs: m.localMs,
      lamport: m.lamport,
      status: m.status,
      viaAgent: m.viaAgent,
      readMs: m.readMs,
      reactions: deleted == true ? const [] : m.reactions,
      reply: deleted == true ? null : m.reply,
      forwarded: deleted != true && m.forwarded,
      editedMs: editedMs ?? m.editedMs,
      deleted: deleted ?? m.deleted,
    );
