// SPDX-License-Identifier: AGPL-3.0-only
// A blocked contact's chat (CONTROL §42, D-174; maintainer decision after the closeness walk-through): the input gives
// way to one quiet line, "You blocked this contact", and Unblock, as Telegram and WhatsApp do. Unblock makes the contact
// Normal with one tap, as the card's picker does (closeness is the owner's own setting: no password).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/messages.dart' show describeError;
import '../../theme/x_theme.dart';
import '../app_scope.dart';

class BlockedLine extends StatelessWidget {
  const BlockedLine(this.c, {super.key});
  final ContactInfo c;

  Future<void> _unblock(BuildContext context) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final err = await m.setCloseness(c.linkId, Closeness.normal);
    if (err != null) messenger?.showSnackBar(SnackBar(content: Text(describeError(l, err))));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final busy = AppScope.of(context).closenessBusy.contains(c.linkId);
    return SafeArea(
      top: false,
      child: Container(
        key: const Key('chat-blocked'),
        margin: const EdgeInsets.fromLTRB(24, 4, 24, 16),
        padding: const EdgeInsets.fromLTRB(16, 4, 4, 4),
        decoration: BoxDecoration(color: XColors.bg2, borderRadius: BorderRadius.circular(24)),
        child: Row(children: [
          Icon(Icons.block_rounded, size: 18, color: XColors.textMute),
          const SizedBox(width: 12),
          Expanded(child: Text(l.chatBlockedLine, style: XText.body.copyWith(color: XColors.textDim))),
          TextButton(
            key: const Key('chat-unblock'),
            onPressed: busy ? null : () => unawaited(_unblock(context)),
            child: Text(l.chatUnblock),
          ),
        ]),
      ),
    );
  }
}
