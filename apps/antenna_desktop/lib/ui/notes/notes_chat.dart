// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self (CONTROL §46, D-196; experimental), as Signal's Note to Self and Telegram's Saved Messages: a chat with
// oneself. The row sits first in Chats with the owner's own picture and a small note badge; the conversation is an
// ordinary chat screen without calls or read ticks: the composer with photos, a file, the microphone and the field;
// each note on the right with its time and one mark, "saved" or "saved and sent to your other devices". The search in
// the header keeps the notes whose text or file name has the words. A note's actions are every chat's, from the one
// table (`message_actions.dart`, T-30): the long press (a right click on a computer) opens the same menu as in a chat,
// a swipe to the right answers a note with a quote, Select picks several; edits, quotes and deletions stay on this
// device (`state/notes.dart`).

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/media_show.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart' show AppModel;
import '../../state/circles.dart';
import '../../state/file_title.dart';
import '../../state/format.dart';
import '../../state/media.dart';
import '../../state/message_actions.dart';
import '../../state/message_ops.dart';
import '../../state/send_review.dart' show NotesReview;
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/album_caption.dart';
import '../chat/attach_sheet.dart';
import '../chat/chat_media.dart' show AlbumItem, AlbumLocal, AlbumWaiting, ChatAlbum, PathVideo;
import '../chat/circle_bubble.dart';
import '../chat/composer.dart' show PhoneComposerExtras;
import '../chat/focused_row.dart';
import '../chat/message_bubble.dart' show DayDivider;
import '../chat/message_marks.dart';
import '../chat/message_menu.dart' show messageOpFailureText, openMessageMenu;
import '../chat/message_row.dart';
import '../chat/paste_files.dart';
import '../chat/text_bubble.dart';
import '../chat/voice_bubble.dart' show VoiceBody;
import '../chat/voice_recorder.dart';
import '../files/file_actions.dart' show FileChooser;
import '../files/file_card.dart' show contentIcon, fileSizeLabel;
import '../files/file_open.dart' show openNoteFile;
import '../files/image_viewer.dart';
import '../files/photo_thumb.dart';
import '../groups/group_chat.dart' show pickGroupMedia;
import '../home/contact_list.dart' show OpenChatScope;
import '../home/row_selection.dart';
import '../send/send_review.dart' show openSendReview;
import '../widgets/badges.dart';
import '../widgets/chat_scroll.dart';

/// From this width the phone shows the list and the conversation side by side (`phoneTwoPaneFrom`).
const _twoPaneFrom = 700.0;

/// Opens Note to Self: on its own screen where the list and the conversation are separate screens (a phone), in the
/// conversation's place otherwise.
void openNotesChat(BuildContext context) {
  final m = AppScope.read(context)..openNotes();
  if (OpenChatScope.maybeOf(context) != null) {
    unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const NotesChatPage())).whenComplete(() {
      if (m.notesOpen) m.openNotes(open: false);
    }));
  }
}

/// The owner's own picture with a small note badge in its corner: the row and the header of Note to Self.
class NotesAvatar extends StatelessWidget {
  const NotesAvatar({super.key, this.size = 40});
  final double size;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final name = m.profileStore?.profileName?.trim();
    final badge = (size * 0.42).clamp(14.0, 22.0);
    return SizedBox(
      width: size,
      height: size,
      child: Stack(clipBehavior: Clip.none, children: [
        XAvatar((name == null || name.isEmpty) ? context.l.notesTitle : name, size: size, picture: m.pictureOfMine()),
        Positioned(
          right: -2,
          bottom: -2,
          child: Container(
            key: const Key('notes-badge'),
            width: badge,
            height: badge,
            decoration: BoxDecoration(
              color: XColors.brand,
              shape: BoxShape.circle,
              border: Border.all(color: XColors.bg1, width: 2),
            ),
            child: Icon(Icons.bookmark_rounded, size: badge * 0.6, color: XColors.markOnBrand),
          ),
        ),
      ]),
    );
  }
}

/// Note to Self's row in the chat list: always first, pinned.
class NotesTile extends StatelessWidget {
  const NotesTile({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final last = m.lastNote;
    final preview = last == null ? l.notesEmptyRow : notePreview(l, last);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: InkWell(
        key: const Key('notes-row'),
        borderRadius: BorderRadius.circular(XRadius.l),
        onTap: () => openNotesChat(context),
        child: AnimatedContainer(
          duration: XMotion.fast,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: m.notesOpen && rowShowsSelection(context) ? XColors.accentSoft : null,
            borderRadius: BorderRadius.circular(XRadius.l),
          ),
          child: Row(children: [
            const NotesAvatar(),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(
                    child: Text(l.notesTitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title),
                  ),
                  const SizedBox(width: 8),
                  Icon(Icons.push_pin_rounded, key: const Key('notes-pinned'), size: 14, color: XColors.textMute),
                  if (last != null) ...[
                    const SizedBox(width: 8),
                    Text(shortStamp(l, last.at, m.now()), style: XText.meta.copyWith(color: XColors.textMute)),
                  ],
                ]),
                const SizedBox(height: 2),
                Text(
                  preview,
                  key: const Key('notes-row-preview'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: XText.body.copyWith(color: XColors.textDim),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

/// What the list's row says about a note.
String notePreview(AppLocalizations l, NoteInfo n) {
  final f = n.file;
  if (f == null) return (n.text ?? '').replaceAll('\n', ' ');
  if (f.isAudio) return l.notesVoice;
  if (isVideoNoteTyped(mediaClassOfTyped(f.mime, f.name), f.name)) return l.composerVideoNote;
  return f.name;
}

/// Note to Self on its own screen (a phone): Back, or the swipe from the left edge, returns to the list. Unfolded to a
/// width that shows the list next to the conversation, it gives way to them, as the other chats' pages do.
class NotesChatPage extends StatelessWidget {
  const NotesChatPage({super.key});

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
      body: const SafeArea(child: NotesChatView(back: true)),
    );
  }
}

/// The conversation with oneself, with its header. [back]: a Back button in the header (its own screen).
class NotesChatView extends StatefulWidget {
  const NotesChatView({super.key, this.back = false});
  final bool back;

  @override
  State<NotesChatView> createState() => _NotesChatViewState();
}

class _NotesChatViewState extends State<NotesChatView> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _search = TextEditingController();
  bool _searching = false;
  ComposerRecorder? _rec;
  final _slide = ValueNotifier<double>(0);

  /// A tap on the microphone shows "Hold to record" for a moment, as the chats' composer does.
  Timer? _holdHintTimer;

  /// The note being edited (its words in the field) and what the field held before.
  String? _editingId;
  String _draftBeforeEdit = '';
  String? _quoteFocused;
  late AppModel _model;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _model = AppScope.read(context);
  }

  void _holdHint() {
    _holdHintTimer?.cancel();
    setState(() {});
    _holdHintTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _holdHintTimer = null);
    });
  }

  ComposerRecorder? _recorder() {
    final have = _rec;
    if (have != null) return have;
    final made = ComposerRecorder.forPhone(
        voiceNotes: PhoneComposerExtras.voice,
        videoNotes: PhoneComposerExtras.video,
        onVoice: _sendVoice,
        onVideo: _sendCircle);
    made?.addListener(() => setState(() {}));
    return _rec = made;
  }

  @override
  void initState() {
    super.initState();
    _text.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    _search.dispose();
    _rec?.dispose();
    _slide.dispose();
    _holdHintTimer?.cancel();
    // Leaving the chat ends its selection, reply and edit, as in every chat
    if (_model.selectingIn(notesChat)) _model.clearSelection();
    _model
      ..cancelReply(notesChat)
      ..cancelEdit(notesChat);
    super.dispose();
  }

  /// A reply or an edit just started (T-30): the field gets the focus, and an edit's words.
  void _followActions(AppModel m) {
    final edit = m.editOf(notesChat);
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
    final q = m.quoteOf(notesChat)?.target.id;
    if (q != null && q != _quoteFocused) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    _quoteFocused = q;
  }

  void _failed(Object? e) {
    if (e == null || !mounted) return;
    final reason = e is XControlException ? e.message : e.toString();
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(context.l.notesSendFailed(reason))));
  }

  Future<void> _send() async {
    final text = _text.text.trim();
    if (text.isEmpty) return;
    final m = AppScope.read(context);
    // A note being edited: the new words replace it, on every own device
    final edit = m.editOf(notesChat);
    if (edit != null) {
      _text.text = _draftBeforeEdit;
      _editingId = null;
      _draftBeforeEdit = '';
      try {
        await m.editMessage(edit, text);
      } on MessageOpException catch (e) {
        if (mounted) {
          ScaffoldMessenger.maybeOf(context)
              ?.showSnackBar(SnackBar(content: Text(messageOpFailureText(context.l, e.reason))));
        }
      }
      return;
    }
    final quote = m.quoteOf(notesChat);
    _text.clear();
    final e = await m.sendNoteText(text, replyTo: quote?.target.id);
    if (e != null) {
      // Nothing is lost: the text comes back into the field
      if (_text.text.isEmpty) _text.text = text;
      _failed(e);
    } else if (quote != null) {
      m.cancelReply(notesChat);
    }
  }

  /// The photo button: the same sheet as a chat's "+" (attach_sheet.dart) where the phone has the recent photos,
  /// otherwise the picker at once.
  Future<void> _photos() => showAttachSheet(
        context,
        allPhotos: () async {
          final paths = await pickGroupMedia(context);
          if (paths.isEmpty || !mounted) return;
          await _sendFiles(paths);
        },
        attachPicked: (paths) async {
          if (mounted) await _sendFiles(paths);
        },
      );

  Future<void> _file() async {
    final path = await FileChooser.instance.pick(context.l.notesAttachFile);
    if (path == null || !mounted) return;
    await _sendFiles([path]);
  }

  /// Picked or pasted photos and files: through the send review (T-29) on a phone and a computer (class B: on a
  /// computer they were saved at once), the field's words as their caption, which becomes the note after them.
  Future<void> _sendFiles(List<String> paths) async {
    final m = AppScope.read(context);
    _failed(await openSendReview(context, NotesReview(keepCaption: (c) {
      if (mounted && _text.text.isEmpty) _text.text = c;
    }), paths, field: m.editOf(notesChat) == null ? _text : null));
  }

  /// A voice or video message (D-213): saved as a note's file like any other; a voice message keeps its length and
  /// waveform for its bubble (D-218).
  Future<void> _sendVoice(String path, VoiceTake? take) async {
    final m = AppScope.read(context);
    if (take != null) {
      _failed(await m.sendNoteVoice(path, durationMs: take.durationMs, waveform: waveformOf(take.levels)));
      return;
    }
    final failed = await m.sendNoteFiles([path]);
    // The daemon keeps its own copy: the take is not needed any more
    if (failed.isEmpty) VoiceFolder.instance?.discard(path);
    _failed(failed.values.firstOrNull);
  }

  /// A video message (D-213): saved as a note's file, its length kept by the note's ID for its circle, as a voice
  /// message's is (a circle that has not played yet said 0:00).
  Future<void> _sendCircle(String path, int durationMs) async {
    _failed(await AppScope.read(context).sendNoteVoice(path, durationMs: durationMs, waveform: const []));
  }

  Future<void> _finishVoice() async {
    await _rec?.send();
  }

  void _toggleSearch() {
    final m = AppScope.read(context);
    setState(() => _searching = !_searching);
    if (!_searching) {
      _search.clear();
      m.searchNotes('');
    }
  }

  @override
  Widget build(BuildContext context) {
    final rec = _recorder();
    final m = AppScope.of(context);
    _followActions(m);
    final selecting = m.selectingIn(notesChat);
    return ColoredBox(
      key: const Key('notes-view'),
      color: XColors.bg1,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _Header(
          back: widget.back,
          searching: _searching,
          search: _search,
          onSearch: _toggleSearch,
        ),
        Divider(height: 1, color: XColors.line),
        const SelectionHeader(chat: notesChat),
        // The circle playing with sound floats over it when it scrolls away (D-213)
        const Expanded(child: CircleFloatHost(child: _Timeline())),
        if (selecting) const SelectionBottomBar(chat: notesChat),
        if (!selecting && rec != null && rec.isVideo && rec.phase != VoicePhase.idle)
          CircleRecordPreview(rec: rec.video!),
        if (!selecting && rec?.phase == VoicePhase.holding) const VoiceLockHint(),
        if (!selecting && _holdHintTimer != null && rec?.phase != VoicePhase.holding) VoiceHoldHint(rec: rec),
        if (!selecting)
          const Padding(
            padding: EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: ComposerActionBar(chat: notesChat),
          ),
        if (!selecting)
          _Composer(
          text: _text,
          focus: _focus,
          rec: rec,
          slide: _slide,
          onSend: () => unawaited(_send()),
          onPhotos: () => unawaited(_photos()),
          onFile: () => unawaited(_file()),
          onPaste: _sendFiles,
          onFinishVoice: () => unawaited(_finishVoice()),
          onHint: _holdHint,
        ),
      ]),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.back, required this.searching, required this.search, required this.onSearch});
  final bool back;
  final bool searching;
  final TextEditingController search;
  final VoidCallback onSearch;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final Widget middle;
    if (searching) {
      middle = TextField(
        key: const Key('notes-search'),
        controller: search,
        autofocus: true,
        onChanged: m.searchNotes,
        style: XText.body,
        decoration: InputDecoration(
          hintText: l.notesSearchHint,
          prefixIcon: const Icon(Icons.search, size: 18),
          isDense: true,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(XRadius.m), borderSide: BorderSide.none),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(XRadius.m), borderSide: BorderSide.none),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        ),
      );
    } else {
      middle = Row(children: [
        const NotesAvatar(),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(l.notesTitle, key: const Key('notes-title'), maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.title),
            Text(
              m.noteDevices > 0 ? l.notesDevices(m.noteDevices) : l.notesThisDeviceOnly,
              key: const Key('notes-devices'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: XText.bodyDim,
            ),
          ]),
        ),
      ]);
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
      child: Row(children: [
        if (back) const BackButton(key: Key('notes-back')) else const SizedBox(width: 12),
        Expanded(child: middle),
        IconButton(
          key: const Key('notes-search-toggle'),
          tooltip: searching ? l.notesCloseSearch : l.notesSearchTooltip,
          icon: Icon(searching ? Icons.close_rounded : Icons.search_rounded),
          onPressed: onSearch,
        ),
      ]),
    );
  }
}

/// The notes, newest at the bottom, with a day line where the day changes.
class _Timeline extends StatelessWidget {
  const _Timeline();

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final notes = m.notes;
    if (notes.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (m.notesQuery.isEmpty) ...[const NotesAvatar(size: 64), const SizedBox(height: 16)],
            Text(
              m.notesQuery.isEmpty ? l.notesEmpty : l.notesNothingFound,
              key: const Key('notes-empty'),
              textAlign: TextAlign.center,
              style: XText.body.copyWith(color: XColors.textDim),
            ),
          ]),
        ),
      );
    }
    final now = m.now();
    final pictures = [for (final n in notes) if (_savedPhoto(n)) n];
    final items = <Widget>[];
    for (var i = 0; i < notes.length; i++) {
      final n = notes[i];
      final prev = i > 0 ? notes[i - 1] : null;
      if (prev == null || !_sameDay(prev.at, n.at)) items.add(DayDivider(dayLabel(l, n.at, now)));
      // Photos saved together are one album, the same [ChatAlbum] every chat draws (a photo still arriving from
      // another device is a tile of it)
      var j = i + 1;
      if (_photo(n)) {
        while (j < notes.length &&
            j - i < albumMax &&
            _photo(notes[j]) &&
            notes[j].from == n.from &&
            _sameDay(notes[j].at, n.at) &&
            (notes[j].ts - notes[j - 1].ts).abs() <= albumGap.inMilliseconds) {
          j++;
        }
      }
      // The text or voice message saved right after the photos is their caption, under them (T-29)
      final caption = _photo(notes[j - 1]) && j < notes.length && _captionOf(notes[j], notes[j - 1]) ? notes[j] : null;
      if (j - i > 1) {
        items.add(_NoteItem(notes[j - 1], pictures: pictures, album: notes.sublist(i, j), caption: caption));
        i = j - (caption == null ? 1 : 0);
        continue;
      }
      items.add(_NoteItem(n, pictures: pictures, caption: caption));
      if (caption != null) i++;
    }
    return ChatKeyboardDismiss(
      phone: m.phone,
      child: ListView.builder(
        key: const Key('notes-timeline'),
        reverse: true,
        physics: chatPhysics(phone: m.phone),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        itemCount: items.length,
        itemBuilder: (context, i) => items[items.length - 1 - i],
      ),
    );
  }

  static bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;
}

/// [n] is a photo ([mediaClassOfTyped], the one classifier), saved here or still arriving.
bool _photo(NoteInfo n) {
  final f = n.file;
  return f != null && (f.saved || f.state == 'arriving') && mediaClassOfTyped(f.mime, f.name).isPhoto;
}

/// [x] is the caption of the photo [photo] ends its album with ([captionFollows]): a text or a voice message from the
/// same device, close after it.
bool _captionOf(NoteInfo x, NoteInfo photo) =>
    (x.file == null ? (x.text ?? '').trim().isNotEmpty : x.file!.isAudio) &&
    captionFollows(sameSender: x.from == photo.from, photoAt: photo.at, textAt: x.at);

/// [n] is a photo saved on this device.
bool _savedPhoto(NoteInfo n) => _photo(n) && n.file!.saved;

/// The one viewer's pictures of the notes [pictures] (saved photos, oldest first).
List<ViewerImage> _viewerOf(List<NoteInfo> pictures) => [
      for (final p in pictures)
        ownPhotoViewerImage(
          id: p.id,
          name: p.file!.name,
          path: p.file!.path!,
          media: mediaClassOfTyped(p.file!.mime, p.file!.name),
          size: p.file!.size,
          savedPath: p.file!.path,
        ),
    ];

/// Note to Self as a chat of the message actions (T-30).
const notesChat = MsgChat.notes();

/// Note [n] as its actions see it; [album]: a photo of photos saved together.
MessageTarget targetOfNote(AppModel m, NoteInfo n, {bool album = false}) {
  final f = n.file;
  final MsgKind kind;
  if (f == null) {
    kind = MsgKind.text;
  } else {
    final c = mediaClassOfTyped(f.mime, f.name);
    kind = switch (c) {
      _ when f.isAudio => MsgKind.voice,
      _ when c.isPhoto => album ? MsgKind.album : MsgKind.photo,
      MediaClass.video => MsgKind.video,
      _ => MsgKind.file,
    };
  }
  return MessageTarget(
    chat: notesChat,
    id: n.id,
    kind: kind,
    chatKind: ChatKind.notes,
    mine: true,
    sentAt: n.at,
    text: f == null ? (m.noteText(n) ?? '') : '',
  );
}

/// One note on the right, with its time and its mark under it; [album]: photos saved together, as one album (this
/// item's note is the last of them). Its actions are every chat's ([MessageRow]: the menu, the swipe, selection).
class _NoteItem extends StatelessWidget {
  const _NoteItem(this.n, {required this.pictures, this.album, this.caption});
  final NoteInfo n;
  final List<NoteInfo> pictures;
  final List<NoteInfo>? album;

  /// The text saved right after the photos, shown under them as their caption (T-29).
  final NoteInfo? caption;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final f = n.file;
    final run = album;
    Widget content;
    if (run != null) {
      final viewer = _viewerOf(pictures);
      content = ChatAlbum.items(<AlbumItem>[
        for (final x in run)
          x.file!.saved
              ? AlbumLocal(id: x.id, path: x.file!.path!, viewer: viewer)
              : AlbumWaiting(x.id),
      ], key: Key('notes-album-${run.first.id}'));
    } else {
      final r = m.noteReply(n.id);
      content = f == null
          ? _TextBubble(n, reply: r)
          : Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
              if (r != null) QuoteInBubble(chat: notesChat, reply: r, messageId: n.id),
              _FileBubble(n, f, pictures: pictures),
            ]);
    }
    final edited = m.noteEditedMs(n.id) != null;
    Widget row = MessageRow(
      target: targetOfNote(m, run?.first ?? n, album: run != null),
      // Each photo of the album is a note of its own; Select takes the whole album, the one bubble on screen (T-41)
      members: run == null ? const [] : [for (final x in run) targetOfNote(m, x, album: true)],
      // Under the row's menu scope, so the gesture finds this note's menu
      child: Builder(
        builder: (inRow) => GestureDetector(
          key: Key('note-${n.id}'),
          behavior: HitTestBehavior.opaque,
          onLongPressStart: (d) => unawaited(openMessageMenu(inRow, d.globalPosition)),
          onSecondaryTapUp: (d) => unawaited(openMessageMenu(inRow, d.globalPosition)),
          child: content,
        ),
      ),
    );
    // The caption (T-29) is a note of its own under the album, with its own row: its menu, swipe, edit and delete
    final under = caption;
    if (under != null) {
      row = CaptionedMedia(
        captionMin: under.file == null ? 0 : voiceCaptionMin,
        fitWords: under.file == null,
        media: row,
        caption: MessageRow(
          target: targetOfNote(m, under),
          child: Builder(
            builder: (inRow) => GestureDetector(
              key: Key('note-${under.id}'),
              behavior: HitTestBehavior.opaque,
              onLongPressStart: (d) => unawaited(openMessageMenu(inRow, d.globalPosition)),
              onSecondaryTapUp: (d) => unawaited(openMessageMenu(inRow, d.globalPosition)),
              child: switch (under.file) {
                // A voice message under the photos, by the same rule as a text
                final f? => Padding(
                    key: Key('voice-caption-${under.id}'),
                    padding: const EdgeInsets.only(top: 2),
                    child: _FileBubble(under, f, pictures: pictures),
                  ),
                null => _TextBubble(under, reply: m.noteReply(under.id), caption: true),
              },
            ),
          ),
        ),
        outgoing: true,
      );
    }
    // The time, "edited" and the mark go under the last note of the item: the caption when there is one
    final tail = under ?? n;
    final tailEdited = under == null ? edited : m.noteEditedMs(under.id) != null;
    final item = Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
        Flexible(
          child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            row,
            Padding(
              padding: const EdgeInsets.only(top: 2, left: 4, right: 4),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (tail.from != null) ...[
                  Flexible(
                    child: Text(l.notesFrom(tail.from!), maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.meta),
                  ),
                  const SizedBox(width: 8),
                ],
                Text(tailEdited ? '${l.msgEdited} · ${hhmm(tail.at)}' : hhmm(tail.at),
                    key: tailEdited ? Key('edited-${tail.id}') : null, style: XText.meta),
                if (tail.from == null) ...[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: tail.synced > 0 ? l.notesSynced : l.notesSaved,
                    child: Icon(
                      tail.synced > 0 ? Icons.done_all_rounded : Icons.check_rounded,
                      key: Key(tail.synced > 0 ? 'note-synced-${tail.id}' : 'note-saved-${tail.id}'),
                      size: 14,
                      color: XColors.textMute,
                    ),
                  ),
                ],
              ]),
            ),
          ]),
        ),
        const SizedBox(width: 4),
      ]),
    );
    // A quote opened (T-30): scrolled to and tinted for a moment, as in a chat
    final focus = m.focusMessageId;
    final focused = focus != null && [for (final x in run ?? [n]) x.id, ?caption?.id].contains(focus);
    return focused ? FocusedRow(id: focus, child: item) : item;
  }
}

class _TextBubble extends StatelessWidget {
  const _TextBubble(this.n, {this.reply, this.caption = false});
  final NoteInfo n;
  final ReplyView? reply;

  /// The caption of the photos right above it (T-29, T-43): close under them, filling the width the caption's layout
  /// gives it (as wide as its words, never narrower than the photos).
  final bool caption;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    // The one bubble of every chat's words (text_bubble.dart); the time and the mark go under it
    final text = TextBubble(id: n.id, text: m.noteText(n) ?? '', mine: true, chat: notesChat, reply: reply, caption: caption);
    return caption ? Padding(padding: const EdgeInsets.only(top: 2), child: text) : text;
  }
}

/// A photo as a picture (a tap opens the viewer), a voice message with Play, anything else as a file with its size.
class _FileBubble extends StatelessWidget {
  const _FileBubble(this.n, this.f, {required this.pictures});
  final NoteInfo n;
  final NoteFileInfo f;
  final List<NoteInfo> pictures;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final id = n.id;
    final kind = mediaClassOfTyped(f.mime, f.name);
    // A video message (D-213): the same circle as in every chat, while its take is here or on its way; one held or no
    // longer on this device is its line saying so below, never a grey circle that does nothing
    final circle = isVideoNoteTyped(kind, f.name);
    if (circle && (f.state == 'arriving' || _onDisk(f))) return CircleNoteBubble(id: n.id, file: f);
    if (f.saved && kind.isPhoto) {
      final viewer = _viewerOf(pictures);
      final index = pictures.indexWhere((p) => p.id == n.id);
      return GestureDetector(
        key: Key('note-photo-$id'),
        onTap: () => unawaited(showImageViewer(context, viewer, initialIndex: index < 0 ? 0 : index)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(XRadius.bubble),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 260, maxHeight: 320),
            // The one photo thumbnail (T-33): a HEIC through the OS as well; nothing to show is a photo tile
            child: PhotoThumb.file(f.path!, media: kind, size: f.size, width: 260),
          ),
        ),
      );
    }
    if (f.saved && f.isAudio && VoicePlayback.shared != null) return _VoiceLine(n, f);
    final icon = switch (f) {
      _ when f.isAudio => Icons.mic_none_rounded,
      _ when kind.isPhoto => Icons.photo_outlined,
      _ when kind == MediaClass.video => Icons.videocam_outlined,
      _ => contentIcon(kind, mime: f.mime, name: f.name),
    };
    final line = _FileLine(n, f, icon: icon, note: switch (f.state) {
      'arriving' => l.notesArriving,
      'held' => l.notesHeld,
      'gone' => l.notesGone,
      // A video message the daemon calls saved whose take is not on this device after all
      _ when circle => l.notesGone,
      _ => null,
    });
    // A video (from the gallery, the files or another device): its first frame, Play and its length, as in every
    // chat; the system's player plays it; its line where the OS cannot open it (the owner's report of 2026-12-04)
    if (!circle && f.saved && kind == MediaClass.video && f.path != null && MediaShow.instance != null) {
      return PathVideo(key: Key('note-video-$id'), id: id, path: f.path!, name: f.name, fallback: line);
    }
    return line;
  }
}

/// A saved note's file is on this device.
bool _onDisk(NoteFileInfo f) {
  final path = f.saved ? f.path : null;
  if (path == null) return false;
  try {
    return File(path).existsSync();
  } on FileSystemException {
    return false;
  }
}

class _FileLine extends StatelessWidget {
  const _FileLine(this.n, this.f, {required this.icon, this.note});
  final NoteInfo n;
  final NoteFileInfo f;
  final IconData icon;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    // A tap opens it (Quick Look on a phone, D-220); the long press stays the note's menu
    return GestureDetector(
      onTap: f.saved ? () => unawaited(openNoteFile(context, f)) : null,
      child: Container(
        key: Key('note-file-${n.id}'),
        constraints: const BoxConstraints(maxWidth: 320),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: XBubble.fill(mine: true), borderRadius: BorderRadius.circular(XRadius.bubble)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, color: XColors.outText),
          const SizedBox(width: 8),
          Flexible(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(f.isAudio && f.name.isEmpty ? l.notesVoice : fileTitle(f.name),
                  key: Key('note-file-name-${n.id}'),
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: XText.body.copyWith(color: XColors.outText)),
              Text(note ?? fileSizeLabel(f.size), style: XText.meta.copyWith(color: XColors.outMeta)),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// A voice message: the one voice bubble of every chat ([VoiceBody]), played from the note's own copy; its length and
/// waveform are this device's recording's, or for a note from another own device the length its check read (D-218).
class _VoiceLine extends StatelessWidget {
  const _VoiceLine(this.n, this.f);
  final NoteInfo n;
  final NoteFileInfo f;

  @override
  Widget build(BuildContext context) {
    final own = VoiceFolder.instance?.sentInfo(n.id);
    return KeyedSubtree(
      key: Key('note-voice-${n.id}'),
      child: VoiceBody(
        id: n.id,
        mine: true,
        durationMs: own?.$1 ?? f.durationMs,
        waveform: own?.$2,
        canPlay: true,
        onToggle: (total) => unawaited(VoicePlayback.shared!.toggle(n.id, f.path!, durationHintMs: total)),
      ),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.text,
    required this.focus,
    required this.rec,
    required this.slide,
    required this.onSend,
    required this.onPhotos,
    required this.onFile,
    required this.onPaste,
    required this.onFinishVoice,
    required this.onHint,
  });
  final TextEditingController text;
  final FocusNode focus;
  final ComposerRecorder? rec;
  final ValueNotifier<double> slide;
  final VoidCallback onSend;
  final VoidCallback onPhotos;
  final VoidCallback onFile;

  /// Pictures and files pasted into the field (T-35).
  final PastedFiles onPaste;
  final VoidCallback onFinishVoice;
  final VoidCallback onHint;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final empty = text.text.trim().isEmpty;
    final r = rec;
    final recording = r != null && r.phase != VoicePhase.idle;
    return Container(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: XColors.line))),
      child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        if (recording) ...[
          Expanded(child: SizedBox(height: 48, child: RecordStrip(rec: r, slide: slide))),
          if (r.phase == VoicePhase.holding)
            VoiceMicButton(key: const Key('notes-mic'), rec: r, slide: slide, onHint: onHint)
          else
            VoiceSendButton(video: r.isVideo, onPressed: onFinishVoice),
        ] else ...[
          IconButton(
            key: const Key('notes-photos'),
            tooltip: l.notesPhotos,
            icon: Icon(Icons.add_photo_alternate_outlined, color: XColors.textDim),
            onPressed: onPhotos,
          ),
          IconButton(
            key: const Key('notes-attach'),
            tooltip: l.notesAttachFile,
            icon: Icon(Icons.attach_file_rounded, color: XColors.textDim),
            onPressed: onFile,
          ),
          Expanded(
            child: CallbackShortcuts(
              bindings: {const SingleActivator(LogicalKeyboardKey.enter): onSend},
              child: PasteFilesScope(
                onFiles: onPaste,
                child: TextField(
                  key: const Key('notes-input'),
                  controller: text,
                  focusNode: focus,
                  contextMenuBuilder: (context, field) => filePasteMenu(context, field, onFiles: onPaste),
                  minLines: 1,
                  maxLines: 6,
                  textCapitalization: TextCapitalization.sentences,
                  style: XText.body,
                  decoration: InputDecoration(
                    hintText: l.notesComposerHint,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(XRadius.xl)),
                  ),
                ),
              ),
            ),
          ),
          if (empty && r != null)
            VoiceMicButton(key: const Key('notes-mic'), rec: r, slide: slide, onHint: onHint)
          else
            IconButton(
              key: const Key('notes-send'),
              tooltip: l.notesSend,
              color: XColors.accent,
              icon: m.notesSending > 0 && empty
                  ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.send_rounded),
              onPressed: empty ? null : onSend,
            ),
        ],
      ]),
    );
  }
}
