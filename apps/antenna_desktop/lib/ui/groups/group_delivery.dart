// SPDX-License-Identifier: AGPL-3.0-only
// Who has my message in a group (D-191) and who read it (D-198), as WhatsApp's "Message info" and Signal's message
// details show it: under each of my own messages a line "Read by 2 of 4" once someone read it (else "Delivered 3 of
// 4", "Delivered to everyone", or "Sent" while nobody has it yet); a tap on it opens the details, one row per member:
// read and when, delivered and when, sent through the admin (for a member this phone has no link with: the admin
// passes it on), or not delivered yet. The daemon keeps the marks; the window shows them.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/format.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/person_avatar.dart';
import 'group_text.dart';

/// "Read by everyone", "Read by 2 of 4", "Delivered 3 of 4", "Delivered to everyone", or "Sent".
String groupDeliveryWords(AppLocalizations l, GroupDelivery d) {
  if (d.readByAll) return l.groupReadAll;
  if (d.readBy > 0) return l.groupReadOf(d.readBy, d.recipients);
  if (d.deliveredTo <= 0) return l.groupDeliverySent;
  if (d.all) return l.groupDeliveredAll;
  return l.groupDeliveredOf(d.deliveredTo, d.recipients);
}

/// Under one of the owner's messages: its time (when [time] is set) and who has it; a tap opens the details. A row
/// of at least 44 points, so a thumb finds it at any text size.
class GroupDeliveryLine extends StatelessWidget {
  const GroupDeliveryLine(this.groupId, this.x, {super.key, this.time});
  final String groupId;
  final GroupMessage x;
  final String? time;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final d = x.delivery;
    if (d == null) {
      return time == null
          ? const SizedBox.shrink()
          : Padding(padding: const EdgeInsets.only(top: 2, left: 4, right: 4), child: Text(time!, style: XText.meta));
    }
    final words = groupDeliveryWords(l, d);
    return Semantics(
      button: true,
      hint: l.groupMessageInfoTitle,
      child: InkWell(
        key: Key('group-delivery-${x.id}'),
        borderRadius: BorderRadius.circular(XRadius.m),
        onTap: () => unawaited(showGroupMessageInfo(context, groupId, x)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(
                child: Text(
                  time == null ? words : '$time · $words',
                  textAlign: TextAlign.end,
                  style: XText.meta.copyWith(color: d.all || d.readBy > 0 ? XColors.accent : XColors.textDim),
                ),
              ),
              Icon(Icons.chevron_right, size: 18, color: XColors.textMute),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The details of one of the owner's messages: who has it.
Future<void> showGroupMessageInfo(BuildContext context, String groupId, GroupMessage x) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => GroupMessageInfoPage(groupId, x)));

class GroupMessageInfoPage extends StatefulWidget {
  const GroupMessageInfoPage(this.groupId, this.x, {super.key});
  final String groupId;
  final GroupMessage x;

  @override
  State<GroupMessageInfoPage> createState() => _GroupMessageInfoPageState();
}

class _GroupMessageInfoPageState extends State<GroupMessageInfoPage> {
  late Future<GroupMessageStatusReply> _status;

  @override
  void initState() {
    super.initState();
    _status = AppScope.read(context).groupMessageStatus(widget.groupId, widget.x.id);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final x = widget.x;
    final what = x.kind == 'file' ? groupFileWord(l, x) : (x.text ?? '');
    return Scaffold(
      key: const Key('group-message-info'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.groupMessageInfoTitle)),
      body: SafeArea(
        child: FutureBuilder<GroupMessageStatusReply>(
          future: _status,
          builder: (context, snap) {
            final s = snap.data;
            return ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
              Align(
                alignment: Alignment.centerRight,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  decoration:
                      BoxDecoration(color: XColors.accentSoft, borderRadius: BorderRadius.circular(XRadius.bubble)),
                  child: Text(what, maxLines: 6, overflow: TextOverflow.ellipsis,
                      style: XText.body.copyWith(fontSize: XType.h3, height: 1.4)),
                ),
              ),
              const SizedBox(height: 16),
              if (snap.hasError)
                Text(l.groupMessageInfoFailed, key: const Key('group-info-failed'), style: XText.bodyDim)
              else if (s == null)
                const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()))
              else ...[
                Text(
                  groupDeliveryWords(
                      l, GroupDelivery(id: s.id, deliveredTo: s.deliveredTo, recipients: s.recipients, readBy: s.readBy)),
                  key: const Key('group-info-count'),
                  style: XText.title,
                ),
                const SizedBox(height: 8),
                for (final r in s.members) _RecipientRow(r, admin: _adminName(l, s), now: m.now()),
                const SizedBox(height: 16),
                Text(l.groupMessageInfoNote, style: XText.bodyDim),
              ],
            ]);
          },
        ),
      ),
    );
  }

  static String _adminName(AppLocalizations l, GroupMessageStatusReply s) {
    for (final r in s.members) {
      if (r.sequencer) return r.contact ?? l.groupAdmin;
    }
    return l.groupAdmin;
  }
}

class _RecipientRow extends StatelessWidget {
  const _RecipientRow(this.r, {required this.admin, required this.now});
  final GroupRecipient r;
  final String admin;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final name = groupMemberName(l, you: false, contact: r.contact);
    final at = r.at == null ? null : DateTime.fromMillisecondsSinceEpoch(r.at!);
    final readAt = r.readAt == null ? null : DateTime.fromMillisecondsSinceEpoch(r.readAt!);
    final (words, color) = switch (r.state) {
      _ when r.isRead => (readAt == null ? l.groupMarkRead : l.groupMarkReadAt(_when(l, readAt)), XColors.accent),
      GroupMark.delivered => (at == null ? l.groupMarkDelivered : l.groupMarkDeliveredAt(_when(l, at)), XColors.accent),
      GroupMark.withAdmin => (l.groupMarkWithAdmin(admin), XColors.textDim),
      _ => (l.groupMarkSending, XColors.textDim),
    };
    return ConstrainedBox(
      key: Key('group-mark-${r.memberId.substring(0, 8)}'),
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(children: [
          PersonAvatar.link(r.linkId, name: name, size: 40),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                Text(name, style: XText.body.copyWith(fontSize: XType.h3)),
                if (r.sequencer) Text(l.groupAdmin, style: XText.bodyDim),
              ]),
              Text(words, style: XText.body.copyWith(color: color)),
              // Read implies delivered: when it came is kept under the read time
              if (r.isRead && at != null)
                Text(l.groupMarkDeliveredAt(_when(l, at)), style: XText.bodyDim.copyWith(fontSize: XType.body)),
            ]),
          ),
          if (r.isRead)
            Icon(Icons.done_all, key: const Key('group-mark-read'), color: XColors.accent)
          else if (r.state == GroupMark.delivered)
            Icon(Icons.done_all, color: XColors.textDim),
        ]),
      ),
    );
  }

  String _when(AppLocalizations l, DateTime at) {
    final today = at.year == now.year && at.month == now.month && at.day == now.day;
    return today ? hhmm(at) : '${shortStamp(l, at, now)} ${hhmm(at)}';
  }
}
