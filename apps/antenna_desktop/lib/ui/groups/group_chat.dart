// SPDX-License-Identifier: AGPL-3.0-only
// A group's conversation (GROUPS.md §7), as WhatsApp, Signal and iMessage show one: every message from someone else
// carries the author's name above its first bubble and their picture beside the last one of a run; system lines sit
// in the middle ("Anna added Boris"); photos and videos are pictures in the conversation, not files (the one-to-one
// chat's own widgets: the poster first, the original's own decoders, the viewer, Save to Photos). Text is a size
// larger than in the window's chats: the family reads it on a phone. The composer's photo button opens the system's
// picker for many at once; they go one by one as the originals (D-159, D-172) with a line saying how far it got.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';

import '../../host/outgoing_staging.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/circles.dart';
import '../../state/file_title.dart';
import '../../state/format.dart';
import '../../state/media.dart';
import '../../state/message_ops.dart';
import '../../state/send_review.dart' show GroupReview;
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/album_caption.dart';
import '../chat/attach_sheet.dart';
import '../chat/chat_media.dart' show AlbumFile, AlbumItem, AlbumWaiting, ChatAlbum, albumable, pictureGallery;
import '../chat/chat_view.dart' show FileRow;
import '../chat/circle_bubble.dart';
import '../chat/composer.dart' show PhoneComposerExtras;
import '../chat/focused_row.dart';
import '../chat/message_bubble.dart' show DayDivider;
import '../chat/message_marks.dart';
import '../chat/message_menu.dart' show messageOpFailureText, openMessageMenu;
import '../chat/message_row.dart';
import '../chat/message_targets.dart';
import '../chat/paste_files.dart';
import '../chat/text_bubble.dart';
import '../chat/voice_recorder.dart';
import '../files/file_card.dart' show contentIcon;
import '../send/send_review.dart' show openSendReview;
import '../widgets/chat_scroll.dart';
import '../widgets/experimental_tag.dart';
import '../widgets/file_name_text.dart';
import '../widgets/person_avatar.dart';
import 'group_call_screen.dart';
import 'group_delivery.dart';
import 'group_info.dart';
import 'group_media.dart';
import 'group_rows.dart';
import 'group_text.dart';
import 'media_many.dart';

/// From this width the phone shows the list and the conversation side by side (`phoneTwoPaneFrom`).
const _twoPaneFrom = 700.0;

/// A group on its own screen (a phone): Back, or the swipe from the left edge, returns to the list. Unfolded to a width
/// that shows the list next to the conversation, it gives way to them, as the one-to-one chat's page does.
class GroupChatPage extends StatelessWidget {
  const GroupChatPage(this.groupId, {super.key});
  final String groupId;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.sizeOf(context).width >= _twoPaneFrom) {
      final route = ModalRoute.of(context);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route != null && route.isActive) Navigator.of(context).removeRoute(route);
      });
    }
    return Scaffold(
      backgroundColor: XColors.bg1,
      body: SafeArea(child: GroupChatView(groupId, back: true)),
    );
  }
}

/// A group's conversation with its header. [back]: a Back button in the header (its own screen).
class GroupChatView extends StatefulWidget {
  const GroupChatView(this.groupId, {super.key, this.back = false});
  final String groupId;
  final bool back;

  @override
  State<GroupChatView> createState() => _GroupChatViewState();
}

class _GroupChatViewState extends State<GroupChatView> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _sending = false;

  late final AppModel _model;

  /// The phone's button: video messages (D-213). A group's files carry no waveform yet, so its button records no voice
  /// messages; the camera is all it offers.
  ComposerRecorder? _rec;
  final _slide = ValueNotifier<double>(0);
  Timer? _holdHintTimer;

  ComposerRecorder? _recorder() {
    final have = _rec;
    if (have != null) return have;
    final made = ComposerRecorder.forPhone(videoNotes: PhoneComposerExtras.video, onVideo: _sendCircle);
    made?.addListener(() => setState(() {}));
    return _rec = made;
  }

  void _holdHint() {
    _holdHintTimer?.cancel();
    setState(() {});
    _holdHintTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _holdHintTimer = null);
    });
  }

  /// A video message goes like the group's photos and videos, always as the original; its take is kept for this side's
  /// own circle once it went.
  Future<void> _sendCircle(String path, int durationMs) async {
    final m = AppScope.read(context);
    await m.sendGroupMedia(widget.groupId, [path],
        original: true,
        onSent: (path, fileId) =>
            VoiceFolder.instance?.keepSent(path, fileId, durationMs: durationMs, waveform: const []));
  }

  @override
  void initState() {
    super.initState();
    _model = AppScope.read(context);
    // A call of the group may be running (D-210): its bar shows at once
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final m = AppScope.read(context);
      if (m.groupCallsAvailable) unawaited(m.refreshGroupCalls(widget.groupId));
    });
  }

  @override
  void dispose() {
    // Leaving the group ends its selection mode (T-30), after this frame
    final m = _model, chat = _chat;
    if (m.selectingIn(chat)) WidgetsBinding.instance.addPostFrameCallback((_) => m.clearSelection());
    _text.dispose();
    _focus.dispose();
    _rec?.dispose();
    _slide.dispose();
    _holdHintTimer?.cancel();
    super.dispose();
  }

  /// The message whose edit the field holds (T-30), the draft put aside for it, the reply last focused for.
  String? _editingId;
  String _draftBeforeEdit = '';
  String? _quoteFocused;

  MsgChat get _chat => MsgChat.group(widget.groupId);

  Future<void> _send() async {
    final text = _text.text.trim();
    if (text.isEmpty || _sending) return;
    final m = AppScope.read(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final l = context.l;
    final failed = l.groupTextFailed;
    // An own text being edited: the new words replace it
    final edit = m.editOf(_chat);
    if (edit != null) {
      _text.text = _draftBeforeEdit;
      _editingId = null;
      try {
        await m.editMessage(edit, text);
      } on MessageOpException catch (e) {
        messenger?.showSnackBar(SnackBar(content: Text(messageOpFailureText(l, e.reason))));
      }
      return;
    }
    final quote = m.quoteOf(_chat);
    setState(() => _sending = true);
    final ok = await m.sendGroupText(widget.groupId, text, replyTo: quote?.target.id);
    if (ok && quote != null) m.cancelReply(_chat);
    if (!mounted) return;
    setState(() => _sending = false);
    if (ok) {
      _text.clear();
    } else {
      messenger?.showSnackBar(SnackBar(content: Text(failed)));
    }
  }

  /// The photo button: the same sheet as a chat's "+" (attach_sheet.dart) where the phone has the recent photos,
  /// otherwise the picker at once; what is picked goes into the group's send review.
  Future<void> _attach() => showAttachSheet(
        context,
        allPhotos: () async {
          final paths = await pickGroupMedia(context);
          if (paths.isEmpty || !mounted) return;
          await _sendPicked(paths);
        },
        attachPicked: (paths) async {
          if (mounted) await _sendPicked(paths);
        },
      );

  /// Picked or pasted photos and files (T-35): the send review first, on a phone and a computer (T-29, class B: on a
  /// computer they went at once, before the words typed for them), with the field's words as their caption.
  Future<void> _sendPicked(List<String> paths) async {
    final m = AppScope.read(context);
    await openSendReview(context, GroupReview(widget.groupId), paths, field: m.editOf(_chat) == null ? _text : null);
  }

  /// A reply or an edit just started here (T-30): the field gets the focus, and an edit's words.
  void _followActions(AppModel m) {
    final edit = m.editOf(_chat);
    if (edit?.id != _editingId) {
      final starting = edit != null;
      final ending = _editingId != null;
      _editingId = edit?.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (starting) {
          if (!ending) _draftBeforeEdit = _text.text;
          _text.text = edit.text;
          _text.selection = TextSelection.collapsed(offset: _text.text.length);
          _focus.requestFocus();
        } else if (ending) {
          _text.text = _draftBeforeEdit;
          _draftBeforeEdit = '';
        }
      });
    }
    final q = m.quoteOf(_chat)?.target.id;
    if (q != null && q != _quoteFocused) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    _quoteFocused = q;
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final g = m.groupById(widget.groupId);
    if (g == null) return const SizedBox.shrink();
    _followActions(m);
    final selecting = m.selectingIn(_chat);
    final rec = m.phone && g.isMember && !selecting ? _recorder() : null;
    return ColoredBox(
      color: XColors.bg1,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _Header(g, back: widget.back),
        Divider(height: 1, color: XColors.line),
        GroupCallBar(g.groupId),
        SelectionHeader(chat: _chat),
        // The circle playing with sound floats over it when it scrolls away (D-213)
        Expanded(child: CircleFloatHost(child: _Timeline(g))),
        GroupSeenOnScreen(g.groupId, latest: m.linesOf(g.groupId).length),
        _SendProgress(g.groupId),
        if (rec != null && rec.isVideo && rec.phase != VoicePhase.idle) CircleRecordPreview(rec: rec.video!),
        if (rec?.phase == VoicePhase.holding) const VoiceLockHint(),
        if (_holdHintTimer != null && rec?.phase != VoicePhase.holding) VoiceHoldHint(rec: rec),
        if (selecting)
          SelectionBottomBar(chat: _chat)
        else if (g.isMember) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: ComposerActionBar(chat: _chat),
          ),
          _Composer(
              controller: _text,
              focus: _focus,
              busy: _sending,
              onSend: _send,
              onAttach: _attach,
              onPaste: _sendPicked,
              rec: rec,
              slide: _slide,
              onHint: _holdHint),
        ] else
          _StateBar(g),
      ]),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.g, {required this.back});
  final GroupInfo g;
  final bool back;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    void info() => unawaited(showGroupInfo(context, g.groupId));
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
      child: Row(children: [
        // The same back as every other screen's (the platform's chevron on an iPhone), not a look of its own
        if (back)
          const BackButton(key: Key('group-back'))
        else
          const SizedBox(width: 12),
        Expanded(
          child: InkWell(
            key: const Key('group-header'),
            borderRadius: BorderRadius.circular(XRadius.l),
            onTap: info,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
              child: Row(children: [
                GroupAvatar(g.name, size: 40, picture: AppScope.of(context).groupPicture(g.photo)),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text(g.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title),
                    // The tag goes under the count when large text leaves no room beside it
                    Wrap(spacing: 8, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center, children: [
                      Text(
                        g.isMember ? l.groupMembersCount(g.members.length) : groupStateWords(l, g),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: XText.bodyDim,
                      ),
                      // Scaled down rather than cut where large text leaves less room than the tag needs
                      const FittedBox(fit: BoxFit.scaleDown, child: ExperimentalTag()),
                    ]),
                  ]),
                ),
              ]),
            ),
          ),
        ),
        GroupCallButtons(g),
        IconButton(
          key: const Key('group-media'),
          tooltip: l.groupMediaTitle,
          icon: const Icon(Icons.photo_library_outlined),
          onPressed: () => unawaited(showGroupMedia(context, g.groupId)),
        ),
      ]),
    );
  }
}

/// Instead of the composer: Join and Decline for an invitation, the wait for a join, or "no longer in this group".
class _StateBar extends StatelessWidget {
  const _StateBar(this.g);
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.read(context);
    return Container(
      key: const Key('group-state-bar'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: XColors.line))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Text(groupStateWords(l, g), textAlign: TextAlign.center, style: XText.body.copyWith(color: XColors.textDim)),
        if (g.isInvited) ...[
          const SizedBox(height: 12),
          Wrap(alignment: WrapAlignment.center, spacing: 8, runSpacing: 8, children: [
            TextButton(onPressed: () => unawaited(m.declineGroup(g.groupId)), child: Text(l.groupDecline)),
            FilledButton(onPressed: () => unawaited(m.acceptGroup(g.groupId)), child: Text(l.groupJoin)),
          ]),
        ],
      ]),
    );
  }
}

/// The messages and lines, newest at the bottom, with a day line where the day changes.
class _Timeline extends StatelessWidget {
  const _Timeline(this.g);
  final GroupInfo g;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final lines = [
      for (final x in m.linesOf(g.groupId))
        if (x.kind == 'text' ||
            x.kind == 'file' ||
            (x.kind == 'event' && x.line != null && groupLineText(l, x.line!) != null))
          x,
    ];
    if (lines.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            g.isMember ? l.groupEmpty : '',
            key: const Key('group-empty'),
            textAlign: TextAlign.center,
            style: XText.body.copyWith(color: XColors.textDim, fontSize: XType.h3),
          ),
        ),
      );
    }
    // The one viewer pages through the group's photos, as in a one-to-one chat
    final gallery = pictureGallery(m, [
      for (final x in lines)
        if (x.file != null) ?m.files[x.file!.id],
    ]);
    final now = m.now();
    final items = <Widget>[];
    for (var i = 0; i < lines.length; i++) {
      final x = lines[i];
      final prev = i > 0 ? lines[i - 1] : null;
      if (prev == null || !_sameDay(prev.at, x.at)) items.add(DayDivider(dayLabel(l, x.at, now)));
      if (x.kind == 'event') {
        items.add(_SystemLine(groupLineText(l, x.line!)!));
        continue;
      }
      // Photos one author sent together are one album, as in a one-to-one chat (the same [ChatAlbum]): a photo whose
      // record has not come yet is a tile of it, never a box of its own that parts it
      var j = i + 1;
      if (!x.deleted && _albumPhoto(m, x)) {
        while (j < lines.length &&
            j - i < albumMax &&
            !lines[j].deleted &&
            _albumPhoto(m, lines[j]) &&
            lines[j].author == x.author &&
            _sameDay(lines[j].at, x.at) &&
            (lines[j].ts - lines[j - 1].ts).abs() <= albumGap.inMilliseconds) {
          j++;
        }
      }
      final run = j - i > 1 ? lines.sublist(i, j) : null;
      final last = lines[j - 1];
      // The text the author sent right after the photos is their caption, under them (T-29)
      final caption = _albumPhoto(m, last) && j < lines.length && _captionOf(lines[j], last) ? lines[j] : null;
      if (caption != null) j++;
      final next = j < lines.length ? lines[j] : null;
      bool sameAuthor(GroupMessage? o) =>
          o != null && o.kind != 'event' && o.author == x.author && _sameDay(o.at, x.at);
      final item = _MessageItem(
        run == null ? x : last,
        groupId: g.groupId,
        first: !sameAuthor(prev),
        last: !sameAuthor(next),
        gallery: gallery,
        album: run,
        caption: caption,
      );
      // A reply's quote opened (T-30): scrolled to and tinted for a moment, as in a chat (a caption with its album)
      final focused = [for (final y in run ?? [x]) y.id, ?caption?.id].contains(m.focusMessageId);
      items.add(focused ? FocusedRow(id: m.focusMessageId!, child: item) : item);
      i = j - 1;
    }
    // Newest at the bottom, the list starting there
    return ChatKeyboardDismiss(phone: m.phone, child: ListView.builder(
      key: Key('group-timeline-${g.groupId.substring(0, 8)}'),
      reverse: true,
      physics: chatPhysics(phone: m.phone),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      // A group page is at most 200 messages: all of them laid out, so a quote can scroll to its message
      scrollCacheExtent: const ScrollCacheExtent.pixels(50000),
      itemCount: items.length,
      itemBuilder: (context, i) => items[items.length - 1 - i],
    ));
  }

  static bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;

  /// [x] is the caption of the photos [photo] ends ([captionFollows]): the same author's text, close after them.
  static bool _captionOf(GroupMessage x, GroupMessage photo) =>
      x.kind == 'text' &&
      !x.deleted &&
      !photo.deleted &&
      (x.text ?? '').trim().isNotEmpty &&
      captionFollows(sameSender: x.author == photo.author, photoAt: photo.at, textAt: x.at);

  /// [x] is a photo that can sit in an album: its record albumable, or before its record the sender's type a photo.
  static bool _albumPhoto(AppModel m, GroupMessage x) {
    final ref = x.file;
    if (x.kind != 'file' || ref == null || x.fileNotReceived) return false;
    final f = m.files[ref.id];
    if (f != null) return albumable(m, f);
    return mediaClassOfTyped(ref.senderMime, x.fileName ?? '').isPhoto;
  }
}

/// "Anna added Boris", in the middle.
class _SystemLine extends StatelessWidget {
  const _SystemLine(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(color: XColors.bg2, borderRadius: BorderRadius.circular(XRadius.l)),
            child: Text(text, textAlign: TextAlign.center, style: XText.body.copyWith(color: XColors.textDim)),
          ),
        ),
      );
}

/// One message: someone else's on the left with their name over the first bubble of a run and their picture beside
/// the last; the owner's own on the right.
class _MessageItem extends StatelessWidget {
  const _MessageItem(this.x,
      {required this.groupId,
      required this.first,
      required this.last,
      required this.gallery,
      this.album,
      this.caption});
  final GroupMessage x;
  final String groupId;
  final bool first;
  final bool last;
  final List<FileInfo> gallery;

  /// Photos sent together, shown as one album (this item's [x] is the last of them).
  final List<GroupMessage>? album;

  /// The text sent right after the photos, shown under them as their caption (T-29).
  final GroupMessage? caption;

  static const _avatar = 36.0;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final own = x.own;
    final name = groupMemberName(l, you: own, contact: x.contact);
    final run = album;
    final Widget content;
    final chat = MsgChat.group(groupId);
    if (x.deleted) {
      content = DeletedBubble(messageId: x.id, outgoing: own);
    } else if (run != null) {
      final head = run.first;
      // What the album carries over it, as a photo's marks: "Forwarded", the quote it answers
      content = Column(crossAxisAlignment: own ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
        MediaMarks(chat: chat, messageId: head.id, reply: head.reply, forwarded: head.forwarded),
        ChatAlbum.items(<AlbumItem>[
          for (final y in run)
            m.files[y.file!.id] == null ? AlbumWaiting(y.file!.id) : AlbumFile(m.files[y.file!.id]!),
        ], key: Key('group-album-${run.first.id.substring(0, 8)}'), gallery: gallery),
      ]);
    } else if (x.kind == 'file') {
      content = Column(crossAxisAlignment: own ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
        MediaMarks(chat: chat, messageId: x.id, reply: x.reply, forwarded: x.forwarded),
        _FileContent(x, gallery: gallery),
      ]);
    } else {
      content = _TextBubble(x, groupId: groupId);
    }
    // The message's actions (T-30): its menu, the swipe to reply and selection, as in every chat
    final first0 = run?.first ?? x;
    Widget acted = MessageRow(
      target: targetOfGroupMessage(m, groupId, first0, album: run != null),
      targetOfFile: run == null
          ? null
          : (f) {
              final y = run.where((y) => y.file?.id == f.id).firstOrNull;
              return y == null ? null : targetOfGroupMessage(m, groupId, y, album: true);
            },
      // Select takes the whole album, the one bubble on screen (T-41)
      members: run == null ? const [] : [for (final y in run) targetOfGroupMessage(m, groupId, y, album: true)],
      child: content,
    );
    // The caption (T-29) is a message of its own under the album, with its own row: its menu, reply, edit, delete
    final under = caption;
    if (under != null) {
      acted = CaptionedMedia(
        fitWords: true,
        media: acted,
        caption: MessageRow(
          key: ValueKey('group-caption-${under.id}'),
          target: targetOfGroupMessage(m, groupId, under),
          child: _TextBubble(under, groupId: groupId, caption: true),
        ),
        outgoing: own,
      );
    }
    // The time, "edited" and the delivery go under the last message of the item: the caption when there is one
    final tail = under ?? x;
    final column = Column(
      crossAxisAlignment: own ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      children: [
        if (!own && first)
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 2),
            child: Text(name, style: XText.label.copyWith(color: XColors.accent, fontSize: XType.body)),
          ),
        acted,
        // Who has my message (D-191): under the last of a run with its time, and under any other one still on its way
        if (own && tail.delivery != null && (last || !tail.delivery!.all))
          GroupDeliveryLine(groupId, tail, time: last ? hhmm(tail.at) : null)
        else if (last)
          Padding(
            padding: const EdgeInsets.only(top: 2, left: 4, right: 4),
            child: Text(tail.editedMs != null ? '${l.msgEdited} · ${hhmm(tail.at)}' : hhmm(tail.at),
                key: tail.editedMs != null ? Key('edited-${tail.id}') : null, style: XText.meta),
          ),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(top: first ? 8 : 2),
      child: Row(
        mainAxisAlignment: own ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!own) ...[
            SizedBox(
              width: _avatar,
              child: last
                  ? PersonAvatar.link(x.linkId, name: name, size: _avatar)
                  : null,
            ),
            const SizedBox(width: 8),
          ],
          Flexible(child: column),
          if (own) const SizedBox(width: 4),
        ],
      ),
    );
  }
}

/// A text of the group: on a phone a long press opens the message's menu (its words are copied or selected from
/// there, T-30); on a computer the text is selectable and its right-click menu has the same actions.
class _TextBubble extends StatelessWidget {
  const _TextBubble(this.x, {required this.groupId, this.caption = false});
  final GroupMessage x;
  final String groupId;

  /// The caption of the photos right above it (T-29, T-43): close under them, filling the width the caption's layout
  /// gives it (as wide as its words, never narrower than the photos).
  final bool caption;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final own = x.own;
    // The one bubble of every chat's words (text_bubble.dart), with a family group's larger words; the time and who
    // has it go under it (D-191)
    final text = TextBubble(
      id: x.id,
      text: x.text ?? '',
      mine: own,
      chat: MsgChat.group(groupId),
      reply: x.reply,
      forwarded: x.forwarded,
      caption: caption,
      large: true,
      wordsKey: Key('group-text-${x.id.substring(0, 8)}'),
    );
    final bubble = caption ? Padding(padding: const EdgeInsets.only(top: 2), child: text) : text;
    if (!m.phone) return bubble;
    return GestureDetector(
      key: Key('group-bubble-${x.id}'),
      behavior: HitTestBehavior.opaque,
      onLongPressStart: (d) => unawaited(openMessageMenu(context, d.globalPosition)),
      child: bubble,
    );
  }
}

/// A photo, video or file: the conversation's own widgets once this window knows the file's record; until then (the
/// sender's description has not been read, the daemon has not listed it yet) a quiet box at the photo's shape.
class _FileContent extends StatelessWidget {
  const _FileContent(this.x, {required this.gallery});
  final GroupMessage x;
  final List<FileInfo> gallery;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final ref = x.file;
    final f = ref == null ? null : m.files[ref.id];
    if (f != null) {
      return FileRow(f, outgoing: x.own, imageGallery: gallery);
    }
    if (x.fileNotReceived) return _FileNotReceived(x);
    return _FilePlaceholder(x);
  }
}

/// A file from a member who is not the owner's contact: the daemon does not take it (D-224), so the name and why,
/// never a box that waits for ever.
class _FileNotReceived extends StatelessWidget {
  const _FileNotReceived(this.x);
  final GroupMessage x;

  @override
  Widget build(BuildContext context) {
    final ref = x.file;
    final kind = ref == null ? MediaClass.other : mediaClassOfTyped(ref.senderMime, x.fileName ?? '');
    return Container(
      key: Key('group-file-not-received-${x.id.substring(0, 8)}'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: XBubble.fill(mine: false), borderRadius: BorderRadius.circular(XRadius.bubble)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(contentIcon(kind, mime: ref?.senderMime ?? '', name: x.fileName ?? ''), color: XColors.textDim),
        const SizedBox(width: 8),
        Flexible(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            FileNameText(fileTitle(x.fileName ?? ''), maxLines: 2, style: XText.body.copyWith(color: XBubble.text(mine: false))),
            Text(context.l.groupFileNotReceived, style: XText.bodyDim),
          ]),
        ),
      ]),
    );
  }
}

class _FilePlaceholder extends StatelessWidget {
  const _FilePlaceholder(this.x);
  final GroupMessage x;

  @override
  Widget build(BuildContext context) {
    final ref = x.file;
    final kind = ref == null ? null : mediaClassOfTyped(ref.senderMime, x.fileName ?? '');
    final video = kind == MediaClass.video;
    final media = kind != null && (kind.isPhoto || video);
    final w = ref?.width, h = ref?.height;
    const side = 240.0;
    final aspect = (w != null && h != null && w > 0 && h > 0) ? (w / h).clamp(0.5, 2.0) : 4 / 3;
    if (!media) {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: XBubble.fill(mine: x.own), borderRadius: BorderRadius.circular(XRadius.bubble)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(contentIcon(kind ?? MediaClass.other, mime: ref?.senderMime ?? '', name: x.fileName ?? ''),
              color: x.own ? XColors.outMeta : XColors.textDim),
          const SizedBox(width: 8),
          Flexible(
              child: FileNameText(fileTitle(x.fileName ?? ''),
                  maxLines: 2, style: XText.body.copyWith(color: XBubble.text(mine: x.own)))),
        ]),
      );
    }
    return Container(
      key: Key('group-file-wait-${x.id.substring(0, 8)}'),
      width: aspect >= 1 ? side : side * aspect,
      height: aspect >= 1 ? side / aspect : side,
      decoration: BoxDecoration(color: XColors.bg2, borderRadius: BorderRadius.circular(XRadius.bubble)),
      child: Center(
        child: Icon(video ? Icons.videocam_outlined : Icons.photo_outlined, size: 32, color: XColors.textMute),
      ),
    );
  }
}

/// "Sending 3 of 12 · originals", or what did not go with Try again.
class _SendProgress extends StatelessWidget {
  const _SendProgress(this.groupId);
  final String groupId;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final p = m.groupSendProgress(groupId);
    if (p == null) return const SizedBox.shrink();
    final running = p.done < p.total;
    return Container(
      key: const Key('group-send-progress'),
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: XColors.line))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        if (running) ...[
          Text(
            l.groupSending(p.done + 1, p.total),
            style: XText.body,
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: p.total == 0 ? null : p.done / p.total, minHeight: 4),
          const SizedBox(height: 4),
          Text(m.mediaOriginalDefault ? l.groupSendingOriginals : l.groupSendingSmaller, style: XText.bodyDim),
        ],
        if (!running && p.failed > 0)
          Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 8, children: [
            Text(l.groupSendFailed(p.failed), style: XText.body.copyWith(color: XColors.danger)),
            TextButton(
              key: const Key('group-send-retry'),
              onPressed: () => unawaited(m.retryGroupMedia(groupId)),
              child: Text(l.groupRetry),
            ),
            TextButton(onPressed: () => m.dismissGroupFailures(groupId), child: Text(l.groupHide)),
          ]),
      ]),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer(
      {required this.controller,
      required this.focus,
      required this.busy,
      required this.onSend,
      required this.onAttach,
      required this.onPaste,
      this.rec,
      required this.slide,
      required this.onHint});
  final TextEditingController controller;
  final FocusNode focus;
  final bool busy;
  final VoidCallback onSend;
  final VoidCallback onAttach;

  /// Pictures and files pasted into the field (T-35).
  final PastedFiles onPaste;

  /// The phone's record button (video messages, D-213), `null` on a computer.
  final ComposerRecorder? rec;
  final ValueNotifier<double> slide;
  final VoidCallback onHint;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final r = rec;
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: XColors.line))),
      child: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, v, _) {
          final recording = r != null && r.phase != VoicePhase.idle;
          // The phone's camera where Send is while the field is empty (D-213), as in the other chats; while it
          // records, the bar is the recording and the button keeps its place and its element (the finger is on it)
          final mic = r != null && (recording ? r.phase == VoicePhase.holding : v.text.trim().isEmpty && !busy);
          return Row(crossAxisAlignment: recording ? CrossAxisAlignment.center : CrossAxisAlignment.end, children: [
            if (recording)
              Expanded(child: SizedBox(height: 48, child: RecordStrip(rec: r, slide: slide)))
            else ...[
              IconButton(
                key: const Key('group-attach'),
                tooltip: l.groupAttach,
                iconSize: 28,
                icon: const Icon(Icons.add_photo_alternate_outlined),
                onPressed: onAttach,
              ),
              Expanded(
                child: CallbackShortcuts(
                  bindings: {const SingleActivator(LogicalKeyboardKey.enter): onSend},
                  child: PasteFilesScope(
                    onFiles: onPaste,
                    child: TextField(
                      key: const Key('group-input'),
                      controller: controller,
                      focusNode: focus,
                      contextMenuBuilder: (context, field) => filePasteMenu(context, field, onFiles: onPaste),
                      minLines: 1,
                      maxLines: 6,
                      textCapitalization: TextCapitalization.sentences,
                      style: XText.body.copyWith(fontSize: XType.h3),
                      decoration: InputDecoration(
                        hintText: l.groupComposerHint,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(XRadius.xl)),
                      ),
                    ),
                  ),
                ),
              ),
            ],
            if (mic)
              VoiceMicButton(key: const Key('group-mic'), rec: r, slide: slide, onHint: onHint)
            else if (recording)
              VoiceSendButton(video: r.isVideo, onPressed: () => unawaited(r.send()))
            else
              IconButton(
                key: const Key('group-send'),
                tooltip: l.groupSend,
                iconSize: 28,
                color: XColors.accent,
                icon: busy
                    ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.send_rounded),
                onPressed: v.text.trim().isEmpty || busy ? null : onSend,
              ),
          ]);
        },
      ),
    );
  }
}

/// Photos and videos from the system's picker, many at once on a phone; one file from the file dialog on a computer.
Future<List<String>> pickGroupMedia(BuildContext context) async {
  final confirm = context.l.groupAttach;
  return MediaManyPicker.pick(confirm);
}

/// Share → Antenna → a group (and the Chats camera capsule's group): the group opens (its own screen unless [wide])
/// with the send review over the shared photos and videos (T-29), whose Send is the one confirmation.
Future<void> sendSharedToGroup(BuildContext context, String groupId, List<String> paths, {required bool wide}) async {
  final m = AppScope.read(context);
  final g = m.groupById(groupId);
  if (g == null) {
    // The group is gone: nothing goes, and copies made for the share are deleted
    for (final p in paths) {
      OutgoingStaging.instance?.release(p);
    }
    return;
  }
  if (paths.isEmpty) return;
  m.openGroup(groupId);
  if (!wide) {
    unawaited(Navigator.of(context)
        .push(MaterialPageRoute<void>(
            settings: RouteSettings(name: groupChatRouteName, arguments: groupId), builder: (_) => GroupChatPage(groupId)))
        .whenComplete(() {
      if (m.openGroupId == groupId) m.openGroup(null);
    }));
  }
  await openSendReview(context, GroupReview(groupId), paths);
}

/// Reports what the opened group shows (`AppModel.groupSeen`) after each frame that changed it, while the app is in
/// front: the only trigger of group read receipts (D-198), as `SeenOnScreen` is for a contact's chat (D-185).
class GroupSeenOnScreen extends StatefulWidget {
  const GroupSeenOnScreen(this.groupId, {super.key, required this.latest});
  final String groupId;

  /// How many lines the group has: a change is a new look.
  final int latest;

  @override
  State<GroupSeenOnScreen> createState() => _GroupSeenOnScreenState();
}

class _GroupSeenOnScreenState extends State<GroupSeenOnScreen> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _report();
  }

  @override
  void didUpdateWidget(GroupSeenOnScreen old) {
    super.didUpdateWidget(old);
    _report();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _report();
    // Back from the app switcher nothing may need drawing: the report waits for a frame, so one is asked for
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _report() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // A window in the background or a phone app behind the lock screen shows nothing
      final life = WidgetsBinding.instance.lifecycleState;
      if (life != null && life != AppLifecycleState.resumed) return;
      unawaited(AppScope.read(context).groupSeen(widget.groupId));
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
