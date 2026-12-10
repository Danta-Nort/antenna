// SPDX-License-Identifier: AGPL-3.0-only
// A wake, an SOS or an "I'm OK" in a chat (x-control/9, CONTROL §42; experimental): a centered line of its own with
// the time, never a bubble (the row's text is empty). An SOS is in the danger color; a wake that arrived but did not
// ring here (the contact is not Family here, or it came past the limits) says so.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/format.dart';
import '../../theme/x_theme.dart';

/// An "I'm OK" row that answers an SOS of this chat (its `ref`, CONTROL §42): on an SOS the ring offers "Got it", so
/// the row says that the signal was seen, not that the person is fine. An SOS outside the loaded history reads as OK.
bool answersSos(AppModel m, String linkId, ChatEntry e) {
  final ref = e.wake?.ref;
  if (!(e.wake?.isOk ?? false) || ref == null) return false;
  return m.chatOf(linkId).any((x) => x.id == ref && (x.wake?.isSos ?? false));
}

/// What the line says (also the chat list's preview); [sos]: an "I'm OK" that answers an SOS ([answersSos]).
String wakeLineText(AppLocalizations l, ChatEntry e, String contact, {bool sos = false}) {
  final w = e.wake;
  if (w == null) return e.text;
  final out = e.outgoing;
  final line = switch (w.kind) {
    RingKind.ok when sos => out ? l.wakeLineSeenOut : l.wakeLineSeenIn(contact),
    RingKind.ok => out ? l.wakeLineOkOut : l.wakeLineOkIn(contact),
    RingKind.sos => out ? l.wakeLineSosOut : l.wakeLineSosIn(contact),
    _ => out ? l.wakeLineOut : l.wakeLineIn(contact),
  };
  return !out && !w.isOk && w.rang == false ? '$line · ${l.wakeLineQuiet}' : line;
}

class WakeLine extends StatelessWidget {
  const WakeLine(this.e, {super.key, required this.contact, this.sos = false});
  final ChatEntry e;
  final String contact;

  /// An "I'm OK" that answers an SOS ([answersSos]).
  final bool sos;

  @override
  Widget build(BuildContext context) {
    final w = e.wake!;
    final color = w.isSos ? XColors.danger : XColors.textDim;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(w.isOk ? Icons.check_circle_outline_rounded : (w.isSos ? Icons.sos_rounded : Icons.alarm_rounded),
              size: 14, color: color),
          const SizedBox(width: 8),
          Flexible(
            child: Text(wakeLineText(context.l, e, contact, sos: sos),
                key: Key('wake-line-${e.id}'),
                textAlign: TextAlign.center,
                style: XText.meta.copyWith(color: color, fontWeight: w.isSos ? FontWeight.w600 : null)),
          ),
          const SizedBox(width: 8),
          Text(hhmm(e.at), style: XText.monoSmall.copyWith(fontSize: XType.small)),
        ]),
      ),
    );
  }
}
