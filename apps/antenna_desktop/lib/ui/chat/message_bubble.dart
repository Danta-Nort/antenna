// SPDX-License-Identifier: AGPL-3.0-only
// Message bubble. A contact's text is data only: no markup, links or formatting (SPEC §9, UI injection).
// States: normal, outgoing with a delivery status, and a stream's final message marked "interrupted". The live bubble
// of a stream that is still being written is in stream_bubble.dart. In a link where agents take part the conversation
// reads like a group chat (D-UI-24): consecutive bubbles of one sender form a group under its name, every sender but
// the owner has a picture, and my agents that run here carry a "this Mac" mark. The text is selectable, copied whole
// from its menu or the button beside it, and a very long one is cut with "Read more", which opens it in the same
// bubble (bubble_text.dart). Its fill is one of the two of every bubble (XBubble), its time and delivery the one
// meta line (MessageMeta).

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/format.dart';
import '../../state/long_text.dart';
import '../../state/message_ops.dart' show MsgChat;
import '../../state/messages.dart';
import '../../theme/x_theme.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';
import '../files/file_card.dart' show fileSizeLabel;
import '../widgets/agent_avatar.dart';
import '../widgets/agent_logo.dart';
import '../widgets/person_avatar.dart';
import 'bubble_text.dart' show HoverCopy;
import 'message_marks.dart';
import 'reactions.dart';
import 'text_bubble.dart';

class MessageBubble extends StatelessWidget {
  const MessageBubble(
    this.e, {
    super.key,
    required this.contact,
    this.contactName,
    this.grouped = false,
    this.signed = false,
    this.endedInterrupted = false,
    this.onApproveAndSend,
    this.onRetry,
    this.onSendAsFile,
    this.peerAgents = const [],
    this.linkId,
    this.caption = false,
  });

  final ChatEntry e;

  /// The link the message is in: with it the bubble takes reactions and shows them (CONTROL §47); without it (a
  /// local chat) neither.
  final String? linkId;

  /// The contact's label: finds its pictures and its agents'.
  final String contact;

  /// What the person sees as the contact's name (D-185); [contact] when not given.
  final String? contactName;
  final bool grouped;

  /// The agents the contact announced (the names one can address), for a message no agent there reads.
  final List<String> peerAgents;

  /// Sign the first bubble of a group with its author (a link where agents take part, D-UI-18).
  final bool signed;

  /// Final message of a stream that broke off (`final` with `end: interrupted`): marked "interrupted".
  final bool endedInterrupted;
  final VoidCallback? onApproveAndSend;
  final VoidCallback? onRetry;

  /// A text the daemon refused as too long for one message: send it into the chat as a file instead of Retry.
  final VoidCallback? onSendAsFile;

  /// The caption of the photos right above it (T-29, T-43, `album_caption.dart`): close under them, as wide as its
  /// words and never narrower than they are; it fills the width its row gives it.
  final bool caption;

  @override
  Widget build(BuildContext context) {
    final out = e.outgoing;
    // Deleted for everyone (D-215): the line in its place, nothing of what it said
    if (e.deleted) {
      return Padding(
        padding: EdgeInsets.only(top: grouped ? 4 : 16),
        child: DeletedBubble(messageId: e.id, outgoing: out, time: hhmm(e.at)),
      );
    }
    final cut = endedInterrupted;
    final failed = e.delivery == Delivery.failed;
    // My agent's message is not mine: its bubble is the agent tint, mine stays brand blue (D-UI-18).
    final byMyAgent = out && e.viaAgent != null;
    // On the blue fill of an outgoing bubble, text and captions use their own colors (contrast ≥ 4.5:1).
    final onFill = out && !failed && !byMyAgent;
    final metaStyle = XText.meta.copyWith(fontSize: 11, color: onFill ? XColors.outMeta : XColors.inMeta);
    // Reactions (CONTROL §47): a message the daemon has (not one still being sent) in a link. On a phone the bubble's
    // own gestures take them, and its text is copied from that menu rather than selected.
    final link = linkId;
    final reactable = link != null && e.seq != null && (e.kind == EntryKind.incoming || e.kind == EntryKind.outgoing);
    final touch = reactable && (AppScope.maybeOf(context)?.phone ?? false);
    // The one bubble of every chat's words (text_bubble.dart); a refused message and my agent's take their own fill
    final bubble = TextBubble(
      id: e.id,
      text: e.text,
      mine: out,
      chat: link == null ? null : MsgChat.link(link),
      reply: e.reply,
      forwarded: e.forwarded,
      caption: caption,
      selectable: !touch,
      onFill: onFill,
      fill: !out
          ? null
          : failed
              ? Color.alphaBlend(XColors.danger.withValues(alpha: 0.10), XColors.bg1)
              : (byMyAgent ? XColors.agentFill : null),
      border: out
          ? (failed
              ? Border.all(color: XColors.danger.withValues(alpha: 0.5))
              : (byMyAgent ? Border.all(color: XColors.agent.withValues(alpha: 0.22)) : null))
          : (cut ? Border.all(color: XColors.warn.withValues(alpha: 0.6)) : null),
      // The one meta line of every bubble kind (T-36): time, "edited", and for mine the delivery mark
      meta: MessageMeta(
        messageId: e.id,
        at: e.at,
        on: onFill ? MetaOn.mine : MetaOn.incoming,
        delivery: out ? e.delivery : null,
        edited: e.editedMs != null,
        lead: [
          // The daemon's word that this message was urgent (CONTROL §33): sent with the flag, or honoured here.
          if (e.urgent) ...[
            Icon(Icons.bolt_rounded,
                key: Key('urgent-${e.id}'), size: 12, color: onFill ? XColors.outMeta : XColors.danger),
            Text('${context.l.bubbleUrgent} · ',
                style: metaStyle.copyWith(color: onFill ? XColors.outMeta : XColors.danger)),
          ],
          if (cut)
            Text('${context.l.streamInterruptedTag} · ',
                style: metaStyle.copyWith(color: onFill ? XColors.outMeta : XColors.warn)),
        ],
      ),
    );
    final groupStart = !grouped;
    // My own messages carry no picture and no name, as in any messenger: the brand-blue bubble on the right is me
    // (D-UI-24). Only an addressee that is not the thread's obvious one is said above them ("→ everyone").
    final mine = out && e.viaAgent == null;
    final touched = reactable ? Reactable(linkId: link, e: e, touch: touch, child: bubble) : bubble;
    final column = Column(
      crossAxisAlignment: out ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      children: [
        // Who wrote it (v5, SPEC §5; D-UI-18, D-UI-24): my agent, the contact, "Bob / claude-backend". Agent names are
        // the contact's data or our own: plain text, no markup.
        if (signed && groupStart && (!mine || e.to == 'everyone')) AuthorLine(e, contact: contactName ?? contact),
        // A caption fills the width the photos' layout gives it, as wide as its words or the photos (T-43). Not a
        // fixed infinite width, which would also be its natural width and make every caption the widest bubble; and
        // no "Copy text" room beside it, so its edges meet the photos' (Copy is in its menu).
        if (caption)
          Row(children: [Expanded(child: touched)])
        else
          HoverCopy(text: e.text, id: e.id, outgoing: out, child: touched),
        if (reactable) ReactionPills(linkId: link, e: e),
        if (failed) _FailedLine(e, onApproveAndSend: onApproveAndSend, onRetry: onRetry, onSendAsFile: onSendAsFile),
        if (out && e.noAgent) _NoAgentLine(e, contact: contactName ?? contact, agents: peerAgents),
      ],
    );
    final above = EdgeInsets.only(top: caption ? 2 : (grouped ? 4 : 16));
    if (!signed || mine || caption) return Padding(padding: above, child: column);
    // A group chat of people and agents: every other sender has a picture, once per group, beside its first bubble;
    // the following bubbles keep the picture's column, so a group reads as one block.
    final Widget picture = SizedBox(
      width: avatarSize,
      child: groupStart
          ? ParticipantAvatar(e, contact: contact, contactName: contactName, key: Key('avatar-${e.id}'))
          : null,
    );
    return Padding(
      padding: above,
      child: Row(
        mainAxisAlignment: out ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!out) ...[picture, const SizedBox(width: 8)],
          Flexible(child: column),
          if (out) ...[const SizedBox(width: 8), picture],
        ],
      ),
    );
  }

  /// The pictures' size in a group chat.
  static const avatarSize = 28.0;
}

/// The picture of a message's sender in a group chat: an agent's ([AgentAvatar]) or the contact's initials. The owner
/// has none.
class ParticipantAvatar extends StatelessWidget {
  const ParticipantAvatar(this.e, {super.key, required this.contact, this.contactName});
  final ChatEntry e;
  final String contact;

  /// The initials come from the name the person sees (D-185); [contact] when not given.
  final String? contactName;

  @override
  Widget build(BuildContext context) {
    final agent = e.viaAgent;
    if (agent != null) {
      return AgentAvatar(AgentRef(agent, mine: e.outgoing, contact: e.outgoing ? null : contact),
          size: MessageBubble.avatarSize);
    }
    return PersonAvatar.label(contact, name: contactName, size: MessageBubble.avatarSize);
  }
}

/// The author over the first bubble of a group, and the addressee when it is not the thread's obvious one ("→ everyone",
/// "→ builder"). One of my agents that runs on this computer gets the "this Mac" mark.
class AuthorLine extends StatelessWidget {
  const AuthorLine(this.e, {super.key, required this.contact});
  final ChatEntry e;
  final String contact;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final out = e.outgoing;
    final agent = e.viaAgent;
    final strong = XText.label.copyWith(fontWeight: FontWeight.w600);
    final children = <Widget>[];
    if (agent != null) {
      children.add(Text(out ? agent : l.viaContactAgent(contact, agent), style: strong.copyWith(color: XColors.agent)));
      if (out) {
        children
          ..add(const SizedBox(width: 8))
          ..add(Text(l.authorYourAgentTag, style: XText.meta.copyWith(color: XColors.textMute)));
        final m = AppScope.maybeOf(context);
        if (m != null && agentOnThisComputer(m, agent, look: AppearanceScope.maybeOf(context))) {
          children
            ..add(const SizedBox(width: 8))
            ..add(ThisComputerTag(key: Key('this-computer-${e.id}')));
        }
      }
    } else if (!out) {
      children.add(Text(contact, style: strong.copyWith(color: XColors.textDim)));
    }
    // The addressee: outgoing in the person's thread can be "everyone"; incoming may name one of my agents.
    final String? to = switch (e.to) {
      'everyone' => l.authorToEveryone,
      'agent' when !out && e.toAgent != null => e.toAgent,
      _ => null,
    };
    if (to != null) {
      if (children.isNotEmpty) children.add(const SizedBox(width: 8));
      children.add(Text(l.authorTo(to), key: Key('author-to-${e.id}'), style: XText.meta.copyWith(color: XColors.textMute)));
    }
    return Padding(
      key: Key('author-${e.id}'),
      padding: const EdgeInsets.only(bottom: 4, left: 2, right: 2),
      child: Row(mainAxisSize: MainAxisSize.min, children: children),
    );
  }
}

/// The contact's node answered that it has no agent by the name this message was addressed to (PROTOCOL §23): it
/// was delivered to the node, its owner has it, but no agent there reads it. The names one can address are the agents
/// the contact announced.
class _NoAgentLine extends StatelessWidget {
  const _NoAgentLine(this.e, {required this.contact, required this.agents});
  final ChatEntry e;
  final String contact;
  final List<String> agents;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final text = [
      l.bubbleNoAgent(e.toAgent ?? '', contact),
      agents.isEmpty ? l.bubbleNoAgentNone : l.bubbleNoAgentList(agents.join(', ')),
    ].join(' ');
    return Padding(
      key: Key('no-agent-${e.id}'),
      padding: const EdgeInsets.only(top: 8),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(Icons.person_off_outlined, size: 14, color: XColors.warn),
          ),
          const SizedBox(width: 8),
          Flexible(child: Text(text, style: XText.meta.copyWith(color: XColors.warn))),
        ]),
      ),
    );
  }
}

class _FailedLine extends StatelessWidget {
  const _FailedLine(this.e, {this.onApproveAndSend, this.onRetry, this.onSendAsFile});
  final ChatEntry e;
  final VoidCallback? onApproveAndSend;
  final VoidCallback? onRetry;
  final VoidCallback? onSendAsFile;

  @override
  Widget build(BuildContext context) {
    final approval = e.approvalId != null;
    final l = context.l;
    final reason = approval
        ? l.bubbleNeedsApproval
        : refusedAsTooLong(e)
            ? l.bubbleTooLong(fileSizeLabel(maxMessageBytes))
            : switch (e.error) {
                null => l.bubbleRejectedByContact,
                'denied' => l.bubbleDenied,
                'rate_limited' => l.bubbleRateLimited,
                'read_only' => l.bubbleReadOnly,
                'rekey_required' => l.bubbleRekeyRequired,
                'recovering' => l.bubbleRecovering,
                'login_required' => l.bubbleLoginRequired,
                // Any other refusal in short words (the code's own where one maps); the raw code and the daemon's
                // text are in the long press
                final c => l.bubbleNotSentBecause(describeError(l, XControlException(c, e.errorMessage ?? ''))),
              };
    final raw = [?e.error, ?e.errorMessage].join(': ');
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(approval ? Icons.gpp_maybe_outlined : Icons.error_outline, size: 14, color: approval ? XColors.warn : XColors.danger),
        const SizedBox(width: 8),
        // The reason gives way to the button: a long one is cut at two lines and Retry stays on screen at a phone's
        // width; the core's own code and text are kept for a long press
        Flexible(
          child: Tooltip(
            message: raw,
            triggerMode: TooltipTriggerMode.longPress,
            child: Text(
              reason,
              key: Key('failed-reason-${e.id}'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: XText.monoSmall.copyWith(color: approval ? XColors.warn : XColors.danger),
            ),
          ),
        ),
        if (onApproveAndSend != null) ...[
          const SizedBox(width: 8),
          TextButton(onPressed: onApproveAndSend, child: Text(l.bubbleApproveAndSend)),
        ] else if (onSendAsFile != null) ...[
          const SizedBox(width: 8),
          TextButton(key: Key('send-as-file-${e.id}'), onPressed: onSendAsFile, child: Text(l.composerSendAsFile)),
        ] else if (onRetry != null) ...[
          const SizedBox(width: 8),
          TextButton(key: Key('retry-${e.id}'), onPressed: onRetry, child: Text(l.bubbleRetry)),
        ],
      ]),
    );
  }
}

class DayDivider extends StatelessWidget {
  const DayDivider(this.label, {super.key});
  final String label;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(color: XColors.bg2, borderRadius: BorderRadius.circular(20)),
            child: Text(label, style: XText.meta.copyWith(color: XColors.textDim, fontWeight: FontWeight.w500)),
          ),
        ),
      );
}

/// UI output in the timeline (a slash command result): not a message, never sent anywhere.
class LocalNote extends StatelessWidget {
  const LocalNote(this.e, {super.key});
  final ChatEntry e;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 640),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: XColors.bg0,
              borderRadius: BorderRadius.circular(XRadius.m),
              border: Border.all(color: XColors.line),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('›', style: XText.mono.copyWith(color: XColors.accent)),
              const SizedBox(width: 8),
              Flexible(child: Text(e.text, style: XText.mono.copyWith(fontSize: 11))),
              const SizedBox(width: 8),
              Text(hhmm(e.at), style: XText.monoSmall.copyWith(fontSize: 11)),
            ]),
          ),
        ),
      );
}

/// Receipt of an action taken on a contact's request (v2, SPEC §9): a service line, not a bubble.
class ReceiptLine extends StatelessWidget {
  const ReceiptLine(this.e, {super.key, required this.contact});
  final ChatEntry e;
  final String contact;

  @override
  Widget build(BuildContext context) {
    final r = e.receipt;
    final l = context.l;
    final who = r == null
        ? (e.receiptOutgoing ? l.receiptYourNode : contact)
        : (r.actor == 'owner' ? (e.receiptOutgoing ? l.receiptYou : contact) : r.actor);
    final what = r == null ? e.text : '${receiptActionLabel(l, r.action)}: ${receiptDecisionLabel(l, r.decision)}';
    final color = switch (r?.decision) {
      'allowed' || 'approved' || 'withdrawn' => XColors.textDim,
      'denied' || 'rate_limited' => XColors.danger,
      _ => XColors.warn,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Center(
        child: Tooltip(
          message: '${e.receiptOutgoing ? l.receiptTooltipMine : l.receiptTooltipContact}'
              '${r == null || r.reason.isEmpty ? '' : '\n${r.reason}'}',
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.receipt_long_outlined, size: 13, color: color),
            const SizedBox(width: 8),
            // Wraps on a phone rather than running off it (an agent's name and a long decision).
            Flexible(child: Text('$who · $what', style: XText.monoSmall.copyWith(color: color))),
            const SizedBox(width: 8),
            Text(hhmm(e.at), style: XText.monoSmall.copyWith(fontSize: 11)),
          ]),
        ),
      ),
    );
  }
}

/// The receipt actions a phone's chat shows in words: what a contact's agent did on this side's request. A file's
/// fate (`accept_file`, `reject_file`, `check_file`) is the file's own bubble; anything else is the protocol's.
const _phoneReceiptActions = {
  'read_inbox', 'inbox', 'read_messages', 'send_message', 'send', 'history', 'share_file', 'request_file', //
  'check:read', 'check:write', 'check:exec', 'deliver',
};

/// The decisions [receiptDecisionLabel] has words for.
const _receiptDecisions = {
  'allowed', 'approved', 'approval_required', 'denied', 'rate_limited', 'withdrawn', 'no_such_agent', //
};

/// Whether the chat shows receipt [e] as a line (D-165, as built 2026-12-01). On a [phone] a chat is a messenger's:
/// the owner's own acts (`you · accept_file: accepted`) are never items, and a contact's receipt shows only when
/// every part of it has words; a computer shows every receipt, as the audit trail it is.
bool receiptShown(ChatEntry e, {required bool phone}) {
  if (!phone) return true;
  final r = e.receipt;
  return r != null &&
      !e.receiptOutgoing &&
      _phoneReceiptActions.contains(r.action) &&
      _receiptDecisions.contains(r.decision);
}

/// The receipt's action in plain words.
String receiptActionLabel(AppLocalizations l, String a) => switch (a) {
      'read_inbox' || 'inbox' || 'read_messages' => l.receiptReadMessages,
      'send_message' || 'send' => l.receiptSentMessage,
      'history' => l.receiptReadHistory,
      'share_file' => l.receiptSentFile,
      'request_file' => l.receiptRequestedFile,
      'withdraw_file' => l.receiptWithdrewFile,
      'check:read' => l.receiptCheckRead,
      'check:write' => l.receiptCheckWrite,
      'check:exec' => l.receiptCheckExec,
      'deliver' => l.receiptDeliver,
      _ => a,
    };

/// The decision in plain words.
String receiptDecisionLabel(AppLocalizations l, String d) => switch (d) {
      'allowed' => l.receiptAllowed,
      'approved' => l.receiptApproved,
      'approval_required' => l.receiptApprovalRequired,
      'denied' => l.receiptDenied,
      'rate_limited' => l.receiptRateLimited,
      'withdrawn' => l.receiptWithdrawn,
      'no_such_agent' => l.receiptNoSuchAgent,
      _ => d,
    };
