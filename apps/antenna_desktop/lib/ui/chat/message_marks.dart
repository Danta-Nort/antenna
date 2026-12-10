// SPDX-License-Identifier: AGPL-3.0-only
// What a message carries of its actions (T-30, D-215), one look in every chat and for every kind: the quote of the
// message it answers (a tap goes to it), "Forwarded" over a forwarded one, "edited" beside the time, "This message was
// deleted" in place of a deleted one; and the composer's bar while a reply or an edit is being written, with ✕. The
// quote's words are the contact's data: plain text, one or two lines.
//
// The time and the delivery mark of every message (T-36): one widget, [MessageMeta], in the bubble's bottom right
// corner for a text, a voice message and a file, and on a dark pill over the corner of a photo, an album or a video,
// as Signal and Telegram draw them. Every kind of my own message shows sent, delivered and read the same way.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart' show AppModel, Delivery;
import '../../state/file_title.dart';
import '../../state/format.dart';
import '../../state/message_actions.dart';
import '../../state/message_ops.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../groups/group_text.dart' show groupMemberName;
import '../widgets/badges.dart' show DeliveryMark;
import '../widgets/contact_name.dart';
import 'message_menu.dart' show authorOf, openMessageMenu;

/// What a message's time and mark sit on.
enum MetaOn {
  /// The other side's bubble ([XColors.inFill]).
  incoming,

  /// My own bubble (the brand blue).
  mine,

  /// A photo, an album or a video: a dark pill over its corner, white on it in both themes.
  media,
}

/// The pill under a time over a photo: dark enough for white words on any picture (≥ 4.5:1 over white).
const metaPill = Color(0x99000000);

/// The time of a message, "edited", and for my own its delivery mark (one check sent, two delivered, two coloured
/// read; D-185): the one meta line of every bubble kind (T-36). [lead] goes before the time (an urgent mark, "interrupted").
class MessageMeta extends StatelessWidget {
  const MessageMeta({
    super.key,
    required this.messageId,
    required this.at,
    this.on = MetaOn.incoming,
    this.delivery,
    this.edited = false,
    this.lead = const [],
  });

  final String messageId;
  final DateTime at;
  final MetaOn on;

  /// My message's delivery; `null` for the other side's (no mark).
  final Delivery? delivery;
  final bool edited;
  final List<Widget> lead;

  /// The meta of a message in a person's chat: mine on the blue fill (or over a picture when [media]).
  factory MessageMeta.of(
    String messageId,
    DateTime at, {
    required bool mine,
    Delivery? delivery,
    bool edited = false,
    bool media = false,
    Key? key,
  }) =>
      MessageMeta(
        key: key,
        messageId: messageId,
        at: at,
        on: media ? MetaOn.media : (mine ? MetaOn.mine : MetaOn.incoming),
        delivery: mine ? delivery : null,
        edited: edited,
      );

  @override
  Widget build(BuildContext context) {
    final color = switch (on) {
      MetaOn.incoming => XColors.inMeta,
      MetaOn.mine => XColors.outMeta,
      MetaOn.media => Colors.white,
    };
    final style = XText.meta.copyWith(fontSize: XType.small, color: color);
    final d = delivery;
    final line = Row(key: Key('meta-$messageId'), mainAxisSize: MainAxisSize.min, children: [
      ...lead,
      if (edited) Text('${context.l.msgEdited} · ', key: Key('edited-$messageId'), style: style),
      Text(hhmm(at), style: style),
      if (d != null) ...[
        const SizedBox(width: 4),
        DeliveryMark(d, key: Key('delivery-$messageId'), size: 13, onFill: on != MetaOn.incoming),
      ],
    ]);
    if (on != MetaOn.media) return line;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: metaPill, borderRadius: BorderRadius.circular(XRadius.l)),
      child: line,
    );
  }
}

/// [media] (a photo, an album, a video) with its [meta] over its bottom right corner, as Signal and Telegram show it.
class MetaOverMedia extends StatelessWidget {
  const MetaOverMedia({super.key, required this.media, required this.meta});
  final Widget media;
  final Widget meta;

  @override
  Widget build(BuildContext context) => Stack(children: [
        media,
        Positioned(right: 8, bottom: 8, child: IgnorePointer(child: meta)),
      ]);
}

/// Who wrote the quoted message, as the chat names them.
String quoteAuthor(BuildContext context, MsgChat chat, ReplyView r) {
  final l = context.l;
  if (r.own) return l.approvalsYou;
  if (chat.isGroup) return groupMemberName(l, you: false, contact: r.contact);
  final c = AppScope.read(context).contactById(chat.linkId!);
  return c == null ? '' : contactName(l, c);
}

/// Go to the quoted message [r] in [chat]: scrolled to and tinted, as a search result is; a quote whose message is not
/// here says so.
Future<void> jumpToQuote(BuildContext context, MsgChat chat, ReplyView r) async {
  final m = AppScope.read(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final missing = context.l.msgQuoteMissing;
  if (chat.isNotes) {
    if (m.notes.any((n) => n.id == r.id)) {
      m.focusMessageId = r.id;
      m.safeNotify();
      return;
    }
    messenger?.showSnackBar(SnackBar(content: Text(missing)));
    return;
  }
  if (chat.groupId case final g?) {
    if (m.linesOf(g).any((x) => x.id == r.id && !x.deleted)) {
      m.focusMessageId = r.id;
      m.safeNotify();
      return;
    }
    messenger?.showSnackBar(SnackBar(content: Text(missing)));
    return;
  }
  final here = m.chats[chat.linkId]?.byId(r.id);
  if (here != null && !here.deleted) {
    m.focusMessageId = r.id;
    m.safeNotify();
    return;
  }
  // An older page may hold it
  if (r.found && await m.revealMessage(chat.linkId!, r.id)) return;
  messenger?.showSnackBar(SnackBar(content: Text(missing)));
}

/// What a quote says of the message it answers: the daemon's snippet, which for a file is its name, said as the file's
/// title without its extension, as the bubble it quotes says it (D-220).
String quoteWords(AppModel m, MsgChat chat, ReplyView reply) {
  final s = reply.snippet;
  if (s.isEmpty) return '…';
  final name = _quotedFileName(m, chat, reply.id);
  return name != null && name == s ? fileTitle(name) : s;
}

/// The name of the file message [id] of [chat], when it is a file this window knows.
String? _quotedFileName(AppModel m, MsgChat chat, String id) {
  if (chat.groupId case final g?) {
    return m.groupLines[g]?.where((x) => x.id == id && x.kind == 'file').firstOrNull?.fileName;
  }
  if (chat.isNotes) return m.notes.where((n) => n.id == id).firstOrNull?.file?.name;
  return m.fileByMessage(id)?.name;
}

/// The quote at the top of a reply's bubble.
class QuoteInBubble extends StatelessWidget {
  const QuoteInBubble({super.key, required this.chat, required this.reply, required this.messageId, this.onFill = false});
  final MsgChat chat;
  final ReplyView reply;
  final String messageId;

  /// On the blue fill of an own bubble.
  final bool onFill;

  @override
  Widget build(BuildContext context) {
    final bar = onFill ? XColors.outText : XColors.accent;
    final name = quoteAuthor(context, chat, reply);
    final words = quoteWords(AppScope.of(context), chat, reply);
    return Semantics(
      button: true,
      label: '$name: $words',
      excludeSemantics: true,
      child: GestureDetector(
        key: Key('quote-$messageId'),
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(jumpToQuote(context, chat, reply)),
        child: Container(
          margin: const EdgeInsets.only(bottom: 4),
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
          decoration: BoxDecoration(
            color: (onFill ? XColors.outText : XColors.accent).withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(XRadius.m),
            border: Border(left: BorderSide(color: bar, width: 3)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: XText.label.copyWith(fontWeight: FontWeight.w600, color: onFill ? XColors.outText : XColors.accent)),
            Text(words,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: XText.bodyDim.copyWith(color: onFill ? XColors.outMeta : XColors.textDim)),
          ]),
        ),
      ),
    );
  }
}

/// "Forwarded", small, over a forwarded message (never who wrote the original).
class ForwardedMark extends StatelessWidget {
  const ForwardedMark({super.key, required this.messageId, this.onFill = false});
  final String messageId;
  final bool onFill;

  @override
  Widget build(BuildContext context) {
    final color = onFill ? XColors.outMeta : XColors.textMute;
    return Padding(
      key: Key('forwarded-$messageId'),
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.forward_rounded, size: 13, color: color),
        const SizedBox(width: 4),
        Text(context.l.msgForwarded, style: XText.meta.copyWith(fontStyle: FontStyle.italic, color: color)),
      ]),
    );
  }
}

/// The marks over a message that has no bubble of its own (a photo, a voice message, a file): forwarded, the quote.
class MediaMarks extends StatelessWidget {
  const MediaMarks({super.key, required this.chat, required this.messageId, this.reply, this.forwarded = false});
  final MsgChat chat;
  final String messageId;
  final ReplyView? reply;
  final bool forwarded;

  @override
  Widget build(BuildContext context) {
    final r = reply;
    if (r == null && !forwarded) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 320),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        if (forwarded) ForwardedMark(messageId: messageId),
        if (r != null) QuoteInBubble(chat: chat, reply: r, messageId: messageId),
      ]),
    );
  }
}

/// In place of a message deleted for everyone.
class DeletedBubble extends StatelessWidget {
  const DeletedBubble({super.key, required this.messageId, required this.outgoing, this.time});
  final String messageId;
  final bool outgoing;
  final String? time;

  @override
  Widget build(BuildContext context) => Align(
        alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
        // Its menu (Select, Delete for me) on a long press or a right click, as any message's
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPressStart: (d) => unawaited(openMessageMenu(context, d.globalPosition)),
          onSecondaryTapUp: (d) => unawaited(openMessageMenu(context, d.globalPosition)),
          child: _box(context),
        ),
      );

  Widget _box(BuildContext context) => Container(
          key: Key('deleted-$messageId'),
          margin: const EdgeInsets.only(top: 4),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(XRadius.bubble),
            border: Border.all(color: XColors.line),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.block_rounded, size: 14, color: XColors.textMute),
            const SizedBox(width: 8),
            Flexible(
              child: Text(context.l.msgDeleted,
                  style: XText.body.copyWith(fontStyle: FontStyle.italic, color: XColors.textDim)),
            ),
            if (time != null) ...[
              const SizedBox(width: 8),
              Text(time!, style: XText.meta.copyWith(fontSize: 11, color: XColors.textMute)),
            ],
          ]),
        );
}

/// Over the composer while a reply or an edit is being written: what it answers (or "Edit message") and ✕.
class ComposerActionBar extends StatelessWidget {
  const ComposerActionBar({super.key, required this.chat});
  final MsgChat chat;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final q = m.quoteOf(chat);
    final edit = m.editOf(chat);
    if (q == null && edit == null) return const SizedBox.shrink();
    final String title;
    final String words;
    final IconData icon;
    final VoidCallback close;
    if (edit != null) {
      title = l.msgEditing;
      words = quoteSnippet(edit.text);
      icon = Icons.edit_outlined;
      close = () => m.cancelEdit(chat);
    } else {
      title = l.msgReplyTo(authorOf(context, q!.target));
      words = q.snippet.isEmpty ? _kindWords(l, q.target.kind) : q.snippet;
      icon = Icons.reply_rounded;
      close = () => m.cancelReply(chat);
    }
    return Container(
      key: Key(edit != null ? 'composer-edit-bar' : 'composer-quote-bar'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      decoration: BoxDecoration(
        // The quoted message's surface: the incoming bubble's fill (XBubble, D-UI-49), apart from the chat's background
        color: XBubble.fill(mine: false),
        borderRadius: BorderRadius.circular(XRadius.l),
        border: Border(left: BorderSide(color: XColors.accent, width: 3)),
      ),
      child: Row(children: [
        Icon(icon, size: 18, color: XColors.accent),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: XText.label.copyWith(fontWeight: FontWeight.w600, color: XColors.accent)),
            Text(words, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.bodyDim),
          ]),
        ),
        IconButton(
          key: const Key('composer-action-close'),
          tooltip: l.commonClose,
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          onPressed: close,
          icon: Icon(Icons.close_rounded, size: 20, color: XColors.textDim),
        ),
      ]),
    );
  }
}

/// The words for a message with no text of its own, in a quote.
String _kindWords(AppLocalizations l, MsgKind k) => switch (k) {
      MsgKind.photo || MsgKind.album => l.notifyPhoto,
      MsgKind.video => l.notifyVideo,
      MsgKind.voice => l.composerVoice,
      MsgKind.file => l.notifyFile,
      MsgKind.text || MsgKind.deleted => '',
    };

/// The snippet a reply to [t] sends as its quote, before the daemon's word: its text, or what it is.
ReplyView localQuote(AppLocalizations l, QuoteDraft q) => ReplyView(
      id: q.target.id,
      snippet: q.snippet.isEmpty ? _kindWords(l, q.target.kind) : q.snippet,
      own: q.target.mine,
      found: true,
      author: q.target.author,
      contact: q.target.contact,
    );
