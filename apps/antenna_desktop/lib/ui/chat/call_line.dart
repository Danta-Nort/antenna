// SPDX-License-Identifier: AGPL-3.0-only
// A call in the chat, as every messenger shows it: one centered line with the direction, the outcome and the time
// ("Call, 12 min", "Missed call", "No answer", "Canceled", "Declined"); a tap calls back with the same kind. Each side
// shows its own view of the call from its own call history (call_log.dart): nothing about it is sent to the contact or
// written into the link's history.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/call_log.dart';
import '../../state/format.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';

/// The words of a call's line.
String callLineText(AppLocalizations l, CallLogEntry e) {
  if (e.answered) {
    final ms = e.durationMs;
    if (ms == null) return e.video ? l.callVideo : l.callVoice;
    final d = ms >= 60000 ? l.callDurationMin(ms ~/ 60000) : l.callDurationSec(ms ~/ 1000);
    return e.video ? l.callLineVideo(d) : l.callLineVoice(d);
  }
  if (!e.outgoing) {
    return e.reason == 'declined' ? l.callLineDeclined : (e.video ? l.callLineMissedVideo : l.callLineMissed);
  }
  return switch (e.reason) {
    'no_answer' => l.callEndNoAnswer,
    'declined' => l.callLineDeclined,
    'busy' => l.callEndBusy,
    'failed' || 'error' || 'no_relay' || 'media_denied' || 'unsupported' => l.callEndFailed,
    _ => l.callLineCanceled,
  };
}

class CallLine extends StatelessWidget {
  const CallLine(this.e, {super.key});
  final CallLogEntry e;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final missed = e.missed && e.reason != 'declined';
    final color = missed ? XColors.danger : XColors.textDim;
    final canCall = m.callsAvailable && m.contactById(e.linkId) != null;
    final dir = missed
        ? Icons.call_missed_rounded
        : (e.outgoing ? Icons.call_made_rounded : Icons.call_received_rounded);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: XSpace.s),
      child: Center(
        child: Material(
          color: XColors.bg1,
          borderRadius: BorderRadius.circular(XRadius.xl),
          child: InkWell(
            key: Key('call-line-${e.id}'),
            borderRadius: BorderRadius.circular(XRadius.xl),
            onTap: canCall ? () => m.startCall(e.linkId, video: e.video) : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: XSpace.m, vertical: XSpace.s),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(dir, size: 16, color: color),
                const SizedBox(width: XSpace.xs),
                Icon(e.video ? Icons.videocam_outlined : Icons.call_outlined, size: 16, color: color),
                const SizedBox(width: XSpace.s),
                Flexible(
                  child: Text(callLineText(context.l, e),
                      style: XText.meta.copyWith(color: missed ? XColors.danger : XColors.text)),
                ),
                const SizedBox(width: XSpace.s),
                Text(hhmm(DateTime.fromMillisecondsSinceEpoch(e.atMs)),
                    style: XText.monoSmall.copyWith(fontSize: XType.small)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
