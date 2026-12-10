// SPDX-License-Identifier: AGPL-3.0-only
// The chat of a contact being added that could not be reached yet (x-control/9, CONTROL §41, D-171): the sender can
// write at once, before the other phone was ever reached. Addressed by the pending contact's ID; everything written
// waits on this device ("Antenna keeps trying to reach Emily. Messages will be delivered when they accept"). Only text:
// no calls, files or other actions until it is a link. The menu has "Stop trying" (the messages written go). When the
// contact pairs, the person moves to the link's chat by themselves: the same waiting messages are on its newest page
// until they are sent, then shown once as ordinary ones.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/format.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/text_bubble.dart';
import '../home/contact_list.dart' show OpenChatScope;
import '../widgets/badges.dart' show DeliveryMark;
import '../widgets/dialog_shell.dart';
import '../widgets/x_buttons.dart';
import 'contacts_text.dart';

/// Opens the chat of the pending contact [p]; on a phone, a link it becomes opens in its own chat ([onChatOpened]).
Future<void> openPendingChat(BuildContext context, PendingInfo p) {
  final open = OpenChatScope.maybeOf(context);
  return Navigator.of(context)
      .push<void>(MaterialPageRoute(builder: (_) => PendingChatPage(p.id, onChatOpened: open)));
}

class PendingChatPage extends StatefulWidget {
  const PendingChatPage(this.id, {super.key, this.onChatOpened});
  final String id;
  final VoidCallback? onChatOpened;

  @override
  State<PendingChatPage> createState() => _PendingChatPageState();
}

class _PendingChatPageState extends State<PendingChatPage> {
  final _text = TextEditingController();
  PendingInfo? _p;
  AppModel? _m;
  bool _leaving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final m = _m = AppScope.read(context)..addListener(_changed);
      unawaited(m.loadPendingChat(widget.id));
    });
  }

  @override
  void dispose() {
    _m?.removeListener(_changed);
    _text.dispose();
    super.dispose();
  }

  /// The pending contact is gone: it became a link (open that chat in its place) or stopped (back to the list).
  void _changed() {
    if (!mounted || _leaving) return;
    final m = AppScope.read(context);
    if (m.pendingContacts.any((x) => x.id == widget.id)) return;
    final p = _p;
    if (p == null) return;
    final link = m.contacts.where((c) => c.label == p.contact).firstOrNull;
    _leaving = true;
    final nav = Navigator.of(context);
    if (link != null) {
      unawaited(m.select(link.linkId).then((_) {
        if (nav.canPop()) nav.pop();
        widget.onChatOpened?.call();
      }));
    } else if (nav.canPop()) {
      nav.pop();
    }
  }

  Future<void> _send() async {
    final text = _text.text;
    if (text.trim().isEmpty) return;
    _text.clear();
    final err = await AppScope.read(context).sendToPending(widget.id, text);
    if (!mounted) return;
    setState(() => _error = err == null ? null : describeContactsError(context.l, err));
  }

  Future<void> _stop(String name) async {
    final l = context.l;
    final m = AppScope.read(context);
    final ok = await showXDialog<bool>(
      context,
      (ctx) => XDialogShell(
        title: l.pendingStopTitle(name),
        icon: Icons.hourglass_disabled_rounded,
        width: 440,
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(l.commonCancel)),
          FilledButton(
            key: const Key('pending-stop-ok'),
            style: XButtons.destructiveFilled(),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(l.pendingStop),
          ),
        ],
        child: Text(l.pendingStopBody, style: XText.body),
      ),
    );
    if (ok != true || !mounted) return;
    _leaving = true;
    final err = await m.cancelPending(widget.id);
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _leaving = false;
        _error = describeContactsError(l, err);
      });
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final p = _p = m.pendingContacts.where((x) => x.id == widget.id).firstOrNull ?? _p;
    final name = p == null || p.contact.trim().isEmpty ? l.requestNoName : p.contact.trim();
    final messages = m.pendingChats[widget.id] ?? const <HistoryItem>[];
    // The request went to the name's server with its texts (D-190): it waits there, not on this device
    final onServer = messages.any((x) => x.status == 'in_mailbox');
    return Scaffold(
      key: const Key('pending-chat'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(
        backgroundColor: XColors.bg1,
        title: Text(name),
        actions: [
          PopupMenuButton<String>(
            key: const Key('pending-menu'),
            tooltip: l.chatMenuTooltip,
            onSelected: (_) => unawaited(_stop(name)),
            itemBuilder: (_) => [
              PopupMenuItem(
                key: const Key('pending-stop'),
                value: 'stop',
                child: Text(l.pendingStop, style: XText.body.copyWith(color: XColors.danger)),
              ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 8), children: [
              for (final msg in messages) _WaitingOut(msg),
            ]),
          ),
          Padding(
            key: const Key('pending-line'),
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 4),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(onServer ? Icons.done_rounded : Icons.hourglass_empty_rounded, size: 14, color: XColors.textMute),
              const SizedBox(width: 8),
              Flexible(
                child: Text(onServer ? l.pendingRequestSent(name) : l.pendingChatLine(name),
                    textAlign: TextAlign.center, style: XText.meta.copyWith(color: XColors.textDim)),
              ),
            ]),
          ),
          if (_error != null)
            Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: ErrorLine(_error!)),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 12),
            child: Row(children: [
              Expanded(
                child: TextField(
                  key: const Key('pending-composer'),
                  controller: _text,
                  minLines: 1,
                  maxLines: 5,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => unawaited(_send()),
                  style: XText.body,
                  decoration: InputDecoration(hintText: l.pendingComposerHint),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('pending-send'),
                tooltip: l.composerSend,
                onPressed: () => unawaited(_send()),
                icon: Icon(Icons.send_rounded, color: XColors.accent),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// A message written to a pending contact: an outgoing bubble with the hourglass of a message that waits.
class _WaitingOut extends StatelessWidget {
  const _WaitingOut(this.m);
  final HistoryItem m;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final model = AppScope.of(context);
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8, left: 48),
        // The one bubble of every chat's words (text_bubble.dart): its @names open, a long one reads whole. No message
        // menu waits here (nothing but text until it is a link), so the words are selected on a phone too
        child: TextBubble(
          key: Key('pending-msg-${m.id}'),
          id: m.id,
          text: m.text,
          mine: true,
          selectable: true,
          meta: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(shortStamp(l, DateTime.fromMillisecondsSinceEpoch(m.localMs), model.now()),
                style: XText.meta.copyWith(color: XColors.outMeta)),
            const SizedBox(width: 4),
            // A text the request carried is on the server at once (D-190): the server's tick, not the hourglass
            DeliveryMark(Delivery.parse(m.status) ?? Delivery.waiting, size: 12, onFill: true),
          ]),
        ),
      ),
    );
  }
}
