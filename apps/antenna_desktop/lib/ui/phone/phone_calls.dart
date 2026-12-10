// SPDX-License-Identifier: AGPL-3.0-only
// The phone's Calls tab, as Signal's: the call history, newest first. Each row: the contact's picture and name (missed
// calls in red), whether it was incoming, outgoing or missed, the time, and the kind (voice or video) on the right; a
// tap calls back with the same kind. A swipe removes a row. The history is the app's own (call_log.dart): the core
// keeps none.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/call_log.dart';
import '../../state/format.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/contact_name.dart';
import '../widgets/person_avatar.dart';

class PhoneCalls extends StatelessWidget {
  const PhoneCalls({super.key, this.bottomInset = 0});

  /// Room left at the bottom for the floating tab bar.
  final double bottomInset;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final log = m.callLog;
    if (log.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.call_outlined, size: 48, color: XColors.textMute),
            const SizedBox(height: 16),
            Text(l.callsEmpty, key: const Key('calls-empty'), style: XText.bodyDim, textAlign: TextAlign.center),
          ]),
        ),
      );
    }
    return ListView.builder(
      key: const Key('calls-list'),
      padding: EdgeInsets.only(top: 8, bottom: bottomInset),
      itemCount: log.length,
      itemBuilder: (context, i) => _CallRow(log[i]),
    );
  }
}

class _CallRow extends StatelessWidget {
  const _CallRow(this.e);
  final CallLogEntry e;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final c = m.contactById(e.linkId);
    final name = c == null ? '…' : contactName(l, c);
    final at = DateTime.fromMillisecondsSinceEpoch(e.atMs);
    final (IconData dirIcon, String dir) = e.missed
        ? (Icons.call_missed_rounded, l.callMissed)
        : e.outgoing
            ? (Icons.call_made_rounded, l.callOutgoing)
            : (Icons.call_received_rounded, l.callIncoming);
    final nameColor = e.missed ? XColors.danger : XColors.text;
    final kind = e.video ? l.callVideo : l.callVoice;
    final canCall = c != null && m.callsAvailable;
    return Dismissible(
      key: ValueKey('call-${e.id}'),
      direction: DismissDirection.endToStart,
      background: Container(
        color: XColors.danger,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 24),
        child: Icon(Icons.delete_outline_rounded, color: XColors.onStatus),
      ),
      onDismissed: (_) => m.forgetCall(e.id),
      child: ListTile(
        key: Key('call-row-${e.id}'),
        minTileHeight: 64,
        leading: PersonAvatar.link(e.linkId, name: name, size: 44),
        title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title.copyWith(color: nameColor)),
        subtitle: Row(children: [
          Icon(dirIcon, size: 14, color: e.missed ? XColors.danger : XColors.textDim),
          const SizedBox(width: 4),
          Flexible(
            child: Text('$dir · ${shortStamp(l, at, m.now())}',
                maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.bodyDim),
          ),
        ]),
        trailing: Icon(e.video ? Icons.videocam_outlined : Icons.call_outlined,
            key: Key('call-kind-${e.video ? 'video' : 'voice'}'), color: XColors.accent, semanticLabel: kind),
        onTap: canCall ? () => m.startCall(e.linkId, video: e.video) : null,
      ),
    );
  }
}
