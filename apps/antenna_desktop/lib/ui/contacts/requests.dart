// SPDX-License-Identifier: AGPL-3.0-only
// Message requests (D-171, CONTACTS §6): someone who found this node's `@name` or used a link it shared can write at
// once, and their first messages wait here instead of in the chats, as Signal's message requests do. One quiet entry at
// the top of the chats list ("Message requests · 2"); a list; and one page per request with only what helps decide:
// the name they gave, their `@name` only when it was proven, how they came ("Not verified" or "Scanned in person"),
// the waiting messages only after a tap (a stranger's text is not shown unasked), and Accept (with the level, 2 by
// default, D-25) / Decline / Block, nothing else. Decline and Block tell the sender nothing, and the page says so.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/format.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../home/contact_list.dart' show OpenChatScope;
import '../security/owner_confirm.dart';
import '../widgets/dialog_shell.dart';
import '../widgets/person_avatar.dart';
import '../widgets/self_level.dart';
import '../widgets/trust_picker.dart';
import '../widgets/x_buttons.dart';
import 'contacts_text.dart';
import 'pending_chat.dart';
import 'verified_mark.dart';

/// The name a request shows: the one the sender gave, or "Someone" when they gave none.
String requestName(AppLocalizations l, RequestInfo r) => r.name.trim().isEmpty ? l.requestNoName : r.name.trim();

/// The entry at the top of the chats list; nothing when no request waits.
class MessageRequestsEntry extends StatelessWidget {
  const MessageRequestsEntry({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final n = m.requests.length;
    if (!m.contactsSupported || n == 0) return const SizedBox.shrink();
    final l = context.l;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: InkWell(
        key: const Key('requests-entry'),
        borderRadius: BorderRadius.circular(XRadius.l),
        onTap: () => unawaited(openRequests(context)),
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(color: XColors.accentSoft, shape: BoxShape.circle),
              child: Icon(Icons.mark_chat_unread_outlined, size: 20, color: XColors.accent),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(l.requestsEntry(n),
                  overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontSize: XType.body)),
            ),
            Icon(Icons.chevron_right_rounded, size: 20, color: XColors.textMute),
          ]),
        ),
      ),
    );
  }
}

/// The list of requests as its own screen; with [groupId], only those that came through that group's link (its info's
/// requests to join).
Future<void> openRequests(BuildContext context, {String? groupId}) {
  final open = OpenChatScope.maybeOf(context);
  return Navigator.of(context)
      .push<void>(MaterialPageRoute(builder: (_) => RequestsPage(onChatOpened: open, groupId: groupId)));
}

class RequestsPage extends StatelessWidget {
  const RequestsPage({super.key, this.onChatOpened, this.groupId});

  /// After Accept, where the list and the chat are separate screens (the phone): opens the chat.
  final VoidCallback? onChatOpened;

  /// Only the requests through this group's link (D-197).
  final String? groupId;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final list = [for (final r in m.requests) if (groupId == null || r.group?.groupId == groupId) r];
    // Requests held back while the list is full (CONTACTS §4.1 as amended 2026-12-05): only a count, they come in as
    // the owner answers these
    final held = groupId == null ? m.heldRequests : 0;
    return Scaffold(
      key: const Key('requests-page'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(
          backgroundColor: XColors.bg1, title: Text(groupId == null ? l.requestsTitle : l.groupJoinRequests)),
      body: SafeArea(
        child: list.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(l.requestsNone,
                        key: const Key('requests-empty'), style: XText.bodyDim, textAlign: TextAlign.center),
                    if (held > 0) _HeldLine(held),
                  ]),
                ),
              )
            : ListView(padding: const EdgeInsets.fromLTRB(8, 8, 8, 24), children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                  child: Text(l.requestsExplain, style: XText.bodyDim),
                ),
                for (final r in list) _RequestRow(r, onChatOpened: onChatOpened),
                if (held > 0) _HeldLine(held),
              ]),
      ),
    );
  }
}

/// "3 more requests are waiting. They appear here as you answer these."
class _HeldLine extends StatelessWidget {
  const _HeldLine(this.count);
  final int count;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(8, 12, 8, 0),
        child: Text(context.l.requestsHeld(count),
            key: const Key('requests-held'), style: XText.bodyDim, textAlign: TextAlign.center),
      );
}

/// "Not your contact Mom": the sender took the name of one of the owner's contacts (the daemon compares).
class NotYourContactLine extends StatelessWidget {
  const NotYourContactLine(this.name, {super.key, this.center = false});
  final String name;
  final bool center;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: center ? MainAxisAlignment.center : MainAxisAlignment.start,
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: XColors.danger),
          const SizedBox(width: XSpace.s),
          Flexible(
            child: Text(context.l.requestNotYourContact(name),
                maxLines: 2, overflow: TextOverflow.ellipsis, style: XText.meta.copyWith(color: XColors.danger)),
          ),
        ],
      );
}

class _RequestRow extends StatelessWidget {
  const _RequestRow(this.r, {this.onChatOpened});
  final RequestInfo r;
  final VoidCallback? onChatOpened;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final name = requestName(l, r);
    return InkWell(
      key: Key('request-${r.id}'),
      borderRadius: BorderRadius.circular(XRadius.l),
      onTap: () => unawaited(Navigator.of(context).push<void>(
          MaterialPageRoute(builder: (_) => RequestPage(r.id, onChatOpened: onChatOpened)))),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Row(children: [
          PersonAvatar.request(r, size: 40),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Flexible(
                  child: Text(name,
                      overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontSize: XType.body)),
                ),
                if (r.username != null) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text('@${r.username}',
                        overflow: TextOverflow.ellipsis, style: XText.meta.copyWith(color: XColors.textDim)),
                  ),
                ],
              ]),
              if (r.nameLikeContact) ...[
                const SizedBox(height: 2),
                NotYourContactLine(name, key: Key('request-not-contact-${r.id}')),
              ],
              const SizedBox(height: 4),
              Text(
                [requestHowLine(l, r), l.requestMessageCount(r.messages)].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: XText.bodyDim,
              ),
            ]),
          ),
          const SizedBox(width: 8),
          Text(shortStamp(l, DateTime.fromMillisecondsSinceEpoch(r.createdMs), m.now()), style: XText.meta),
        ]),
      ),
    );
  }
}

/// How the sender came, in a few words.
String requestHowLine(AppLocalizations l, RequestInfo r) => switch (r.via) {
      // Through a group's link (D-197): what they want is the group
      _ when r.group != null => l.requestWantsJoin(r.group!.name),
      ContactVia.qr => l.verifyScannedInPerson,
      ContactVia.username => l.requestViaUsername,
      _ => l.requestViaLink,
    };

/// One request: who, how, the messages after a tap, and the three answers.
class RequestPage extends StatefulWidget {
  const RequestPage(this.id, {super.key, this.onChatOpened});
  final String id;
  final VoidCallback? onChatOpened;

  @override
  State<RequestPage> createState() => _RequestPageState();
}

class _RequestPageState extends State<RequestPage> {
  List<RequestMessage>? _messages;
  bool _busy = false;
  String? _error;

  /// Kept once known, so the page still has the request while it closes after an answer.
  RequestInfo? _r;

  Future<void> _show() async {
    setState(() => _busy = true);
    try {
      final list = await AppScope.read(context).openRequest(widget.id);
      if (mounted) setState(() => _messages = list);
    } on XClientException catch (e) {
      if (mounted) setState(() => _error = describeContactsError(context.l, e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _accept(RequestInfo r) async {
    final l = context.l;
    final m = AppScope.read(context);
    // The phone accepts with one tap at level 2 (the PIN or Face ID is the only question; the level changes later in
    // the contact card); the computer asks for the level first.
    final level = m.phone ? 2 : await showXDialog<int>(context, (ctx) => _AcceptDialog(name: requestName(l, r)));
    if (level == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? linkId;
    final (done, err) = await confirmOwner(
      context,
      action: l.requestAcceptAction(requestName(l, r)),
      cli: 'antenna request accept ${r.id} --trust $level',
      run: (auth) => m.acceptRequest(r.id, trust: level, auth: auth, onLinked: (id) => linkId = id),
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (err != null) _error = describeContactsError(l, err);
    });
    if (!done) return;
    // The new contact's chat opens, with the messages that waited.
    final id = linkId;
    if (id != null && m.contactById(id) != null) await m.select(id);
    if (!mounted) return;
    final nav = Navigator.of(context);
    nav.popUntil((route) => route.isFirst);
    widget.onChatOpened?.call();
  }

  Future<void> _drop(RequestInfo r, {required bool block}) async {
    final l = context.l;
    final m = AppScope.read(context);
    final name = requestName(l, r);
    final ok = await showXDialog<bool>(
      context,
      (ctx) => XDialogShell(
        title: block ? l.requestBlockTitle(name) : l.requestDeclineTitle(name),
        icon: block ? Icons.block_rounded : Icons.close_rounded,
        width: 440,
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(l.commonCancel)),
          FilledButton(
            key: Key(block ? 'request-block-ok' : 'request-decline-ok'),
            style: XButtons.destructiveFilled(),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(block ? l.requestBlock : l.requestDecline),
          ),
        ],
        child: Text(block ? l.requestBlockBody : l.requestDeclineBody, style: XText.body),
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    final err = block ? await m.blockRequest(r.id) : await m.declineRequest(r.id);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (err != null) _error = describeContactsError(l, err);
    });
    if (err == null) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final r = _r = m.requests.where((x) => x.id == widget.id).firstOrNull ?? _r;
    if (r == null) {
      return Scaffold(backgroundColor: XColors.bg1, appBar: AppBar(backgroundColor: XColors.bg1));
    }
    final name = requestName(l, r);
    final messages = _messages;
    return Scaffold(
      key: const Key('request-page'),
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.requestTitle)),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: ListView(padding: const EdgeInsets.fromLTRB(24, 16, 24, 16), children: [
                  Center(child: PersonAvatar.request(r, size: 72)),
                  const SizedBox(height: 16),
                  Text(name, key: const Key('request-name'), style: XText.h2, textAlign: TextAlign.center),
                  if (r.nameLikeContact) ...[
                    const SizedBox(height: 4),
                    NotYourContactLine(name, key: const Key('request-not-contact'), center: true),
                  ],
                  if (r.username != null) ...[
                    const SizedBox(height: 4),
                    Text('@${r.username}',
                        key: const Key('request-username'), style: XText.body.copyWith(color: XColors.textDim),
                        textAlign: TextAlign.center),
                  ],
                  const SizedBox(height: 12),
                  Center(child: VerifiedMark(verified: r.via == ContactVia.qr, scanned: r.via == ContactVia.qr)),
                  const SizedBox(height: 16),
                  Text(requestWhoLine(l, r), style: XText.bodyDim, textAlign: TextAlign.center),
                  const SizedBox(height: 24),
                  if (messages == null)
                    Center(
                      child: OutlinedButton.icon(
                        key: const Key('request-show-messages'),
                        onPressed: _busy || r.messages == 0 ? null : () => unawaited(_show()),
                        icon: const Icon(Icons.visibility_outlined, size: 18),
                        label: Text(r.messages == 0 ? l.requestNoMessages : l.requestShowMessages(r.messages)),
                      ),
                    )
                  else
                    for (final msg in messages) _WaitingBubble(msg),
                  if (_error != null) ErrorLine(_error!, key: const Key('request-error')),
                  const SizedBox(height: 24),
                  Text(l.requestSilent, style: XText.meta, textAlign: TextAlign.center),
                ]),
              ),
            ),
          ),
          Container(
            decoration: BoxDecoration(border: Border(top: BorderSide(color: XColors.line))),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Row(children: [
                Expanded(
                  child: TextButton(
                    key: const Key('request-block'),
                    style: XButtons.destructive(),
                    onPressed: _busy ? null : () => unawaited(_drop(r, block: true)),
                    child: FittedBox(fit: BoxFit.scaleDown, child: Text(l.requestBlock)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    key: const Key('request-decline'),
                    onPressed: _busy ? null : () => unawaited(_drop(r, block: false)),
                    child: FittedBox(fit: BoxFit.scaleDown, child: Text(l.requestDecline)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton(
                    key: const Key('request-accept'),
                    onPressed: _busy ? null : () => unawaited(_accept(r)),
                    child: FittedBox(fit: BoxFit.scaleDown, child: Text(l.requestAccept)),
                  ),
                ),
              ]),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Who this is, as far as Antenna knows it, in one sentence.
String requestWhoLine(AppLocalizations l, RequestInfo r) => switch (r.via) {
      _ when r.group != null => l.requestWhoGroup(r.group!.name),
      ContactVia.qr => l.requestWhoQr,
      ContactVia.username => r.username != null ? l.requestWhoUsernameProven : l.requestWhoUsername,
      _ => l.requestWhoLink,
    };

/// A waiting message: the stranger's text in a plain incoming bubble, its time under it.
class _WaitingBubble extends StatelessWidget {
  const _WaitingBubble(this.m);
  final RequestMessage m;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final model = AppScope.of(context);
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8, right: 48),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        decoration: BoxDecoration(color: XColors.bg2, borderRadius: BorderRadius.circular(XRadius.bubble)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(m.text, style: XText.body),
          if (m.atMs > 0) ...[
            const SizedBox(height: 4),
            Text(shortStamp(l, DateTime.fromMillisecondsSinceEpoch(m.atMs), model.now()), style: XText.meta),
          ],
        ]),
      ),
    );
  }
}

/// Accept: the level the contact starts at (2 by default, D-25), as when adding someone.
class _AcceptDialog extends StatefulWidget {
  const _AcceptDialog({required this.name});
  final String name;

  @override
  State<_AcceptDialog> createState() => _AcceptDialogState();
}

class _AcceptDialogState extends State<_AcceptDialog> with SelfLevelOnce {
  int _level = 2;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return XDialogShell(
      key: const Key('request-accept-dialog'),
      title: l.requestAcceptTitle(widget.name),
      icon: Icons.person_add_alt_1_outlined,
      width: 520,
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.commonCancel)),
        FilledButton(
          key: const Key('request-accept-ok'),
          onPressed: () => Navigator.pop(context, _level),
          child: Text(l.requestAccept),
        ),
      ],
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Text(l.pairYourTrust, style: XText.label),
        const SizedBox(height: 8),
        TrustPicker(value: _level, onChanged: (v) => setState(() => _level = v), confirmSelf: confirmSelfOnce),
      ]),
    );
  }
}

/// A contact this node is adding that could not be reached yet (x-control/9, `contacts.pending`): its name and that
/// Antenna keeps trying. A tap opens its chat ([PendingChatPage]: write now, or stop trying).
class PendingContactTile extends StatelessWidget {
  const PendingContactTile(this.p, {super.key});
  final PendingInfo p;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final name = p.contact.trim().isEmpty ? l.requestNoName : p.contact.trim();
    final line = [
      l.chatAwaitingReach,
      if (p.waiting > 0) l.requestMessageCount(p.waiting),
    ].join(' · ');
    return InkWell(
      key: Key('pending-${p.id}'),
      borderRadius: BorderRadius.circular(XRadius.l),
      onTap: () => unawaited(openPendingChat(context, p)),
      child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(children: [
        Opacity(opacity: 0.6, child: PersonAvatar.pending(p, size: 40)),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, overflow: TextOverflow.ellipsis, style: XText.title.copyWith(fontSize: XType.body)),
            const SizedBox(height: 4),
            Row(children: [
              Icon(Icons.hourglass_empty_rounded, size: 12, color: XColors.textMute),
              const SizedBox(width: 4),
              Expanded(child: Text(line, maxLines: 2, overflow: TextOverflow.ellipsis, style: XText.bodyDim)),
            ]),
          ]),
        ),
        const SizedBox(width: 8),
        Text(shortStamp(l, DateTime.fromMillisecondsSinceEpoch(p.createdMs), m.now()), style: XText.meta),
      ]),
      ),
    );
  }
}
