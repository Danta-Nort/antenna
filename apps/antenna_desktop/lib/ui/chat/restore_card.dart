// SPDX-License-Identifier: AGPL-3.0-only
// A contact's device asks to restore the history it lost (CONTROL §12, D-164 amended 2026-12-07): one card under the
// chat's header, in plain words, with Allow and Decline. The daemon resends nothing until the owner allows; a decline
// (or a week without an answer) drops the request, and the contact is told nothing. The advice says when to allow:
// only when the person said they lost or reset their device, since a stolen phone's keys can ask the same.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/format.dart';
import '../../state/messages.dart' show describeError;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/contact_name.dart';

class RestoreCard extends StatelessWidget {
  const RestoreCard(this.c, this.r, {super.key});
  final ContactInfo c;
  final RestoreRequest r;

  Future<void> _answer(BuildContext context, {required bool allow}) async {
    final m = AppScope.read(context);
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final err = await m.answerRestore(c.linkId, allow: allow);
    if (err != null) messenger?.showSnackBar(SnackBar(content: Text(describeError(l, err))));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final name = contactName(l, c);
    final busy = AppScope.of(context).restoreBusy.contains(c.linkId);
    String day(int ms) => formatDate(l, DateTime.fromMillisecondsSinceEpoch(ms));
    final color = XColors.warn;
    return Container(
      key: const Key('restore-card'),
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      decoration: xGlow(
        radius: XRadius.m,
        color: color,
        strength: 0.9,
        fill: Color.alphaBlend(color.withValues(alpha: 0.10), XColors.bg1),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.history_rounded, color: color, size: 22),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l.restoreAsks(name, r.count), key: const Key('restore-title'), style: XText.title),
            const SizedBox(height: 4),
            if (r.fromMs > 0 && r.toMs > 0)
              Text(l.restoreSpan(day(r.fromMs), day(r.toMs)), key: const Key('restore-span'), style: XText.bodyDim),
            Text(l.restoreAdvice(name), style: XText.bodyDim),
            const SizedBox(height: 4),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Wrap(spacing: 8, children: [
                TextButton(
                  key: const Key('restore-decline'),
                  onPressed: busy ? null : () => unawaited(_answer(context, allow: false)),
                  child: Text(l.restoreDecline),
                ),
                TextButton(
                  key: const Key('restore-allow'),
                  onPressed: busy ? null : () => unawaited(_answer(context, allow: true)),
                  child: Text(l.restoreAllow),
                ),
              ]),
            ),
          ]),
        ),
      ]),
    );
  }
}
