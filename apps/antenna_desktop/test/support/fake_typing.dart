// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's "typing" (x-control/9, CONTROL §52, D-231): every `typing` the window sends, in order, answered
// with the outcome the test set. The rules themselves (the presence rule, the contact's feature, one frame per 5 s)
// are the daemon's and are checked by its live tests; this only plays the contract.

import 'package:antenna_desktop/protocol/x_control.dart';

mixin FakeTyping {
  /// Every `typing`, in order, as the window sent it.
  final typingRequests = <TypingRequest>[];

  /// The outcome every `typing` gets.
  String typingOutcome = 'sent';

  Reply typingCall(TypingRequest r) {
    typingRequests.add(r);
    return TypingReply(TypingInfo(contact: r.contact, linkId: r.contact, on: r.on, outcome: typingOutcome));
  }
}
