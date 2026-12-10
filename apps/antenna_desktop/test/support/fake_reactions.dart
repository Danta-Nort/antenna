// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's reactions (x-control/9, CONTROL §47): `react` replaces the owner's reaction on the message in the
// history it serves and answers what is under it now, or raises the refusal the test set. The rules themselves (one
// emoji, the message of this link, the contact's feature) are the daemon's and are checked by its live tests; this
// only plays the contract.

import 'package:antenna_desktop/protocol/x_control.dart';

mixin FakeReactions {
  Map<String, List<HistoryItem>> get historyMap;

  /// Every `react`, in order, as the window sent it.
  final reactRequests = <ReactRequest>[];

  /// The next `react` raises this instead of answering.
  XControlException? reactRefusal;

  Reply reactCall(ReactRequest r) {
    reactRequests.add(r);
    if (reactRefusal case final e?) {
      reactRefusal = null;
      throw e;
    }
    final list = historyMap[r.contact];
    final i = list?.indexWhere((m) => m.id == r.id) ?? -1;
    if (list == null || i < 0) throw const XControlException(XErrorCode.notFound, 'no such message');
    final m = list[i];
    final reactions = [
      for (final x in m.reactions)
        if (!x.mine) x,
      if (r.emoji != null) ReactionView(emoji: r.emoji!, mine: true),
    ];
    list[i] = HistoryItem.fromJson({
      'seq': m.seq, 'id': m.id, 'direction': m.direction, 'kind': m.kind, 'text': m.text, 'ts': m.ts, //
      'local_ms': m.localMs, 'lamport': m.lamport, 'status': m.status,
      'reactions': [
        for (final x in reactions) {'emoji': x.emoji, 'mine': x.mine},
      ],
    });
    return ReactionsReply(ReactionsInfo(contact: r.contact, linkId: r.contact, id: r.id, reactions: reactions));
  }
}
