// SPDX-License-Identifier: AGPL-3.0-only
// The send review on the phone (T-29), Signal's and the iPhone's pre-send screen: every way of attaching on the phone
// (the library, the camera, Files, the share sheet, the Chats camera capsule, a pasted picture) opens it, in every chat
// that takes photos (a person's, Support, an agent's chat, a group, Note to Self), and only its Send sends
// (`sendReviewed`, state/send_review.dart). The current photo large, ✕ at the top left and who it goes to at the top
// right; a strip of everything picked, where a tap shows one and the trash on the one shown takes it out; crop and
// rotate, drawing, and Add more; the caption and Send. A file that is not a photo shows as a file (its name and size)
// and goes the same way, without the photo tools; a video is its first frame, Play and its length. Always dark, as
// every messenger's photo screens are.
//
// The caption may be a voice message (owner, 2026-12-04: no voice message could be recorded for photos): in the chats
// that take voice messages (a contact's, Note to Self) the microphone sits beside Send while the caption is empty, the
// same recorder as the chat's bar (hold, slide left to cancel, slide up to lock); letting go, or Send on a locked one,
// sends the photos with the voice message right after them, drawn under the album as a typed caption is.
//
// A computer's chat with a contact keeps its composer chips (a drop, the paperclip, a paste); a group's and Note to
// Self's attach and paste open the review on a computer too, so that nothing goes before Send in any chat (class B).

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../host/outgoing_staging.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../state/app_model.dart';
import '../../state/circles.dart';
import '../../state/file_title.dart';
import '../../state/media.dart';
import '../../state/send_review.dart';
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/chat_media.dart' show LocalVideoPreview;
import '../chat/composer.dart' show PhoneComposerExtras;
import '../chat/voice_recorder.dart';
import '../files/file_card.dart' show contentIcon, fileSizeLabel;
import '../files/photo_pager.dart';
import '../files/photo_thumb.dart';
import '../groups/media_many.dart';
import '../home/chat_menu.dart' show chatTitle;
import '../widgets/x_buttons.dart';
import 'photo_crop_page.dart';
import 'photo_edit.dart';
import 'photo_markup_page.dart';

/// Opens the review over [paths] for [target] and sends what the person sends from it; nothing goes on ✕. Returns
/// the error Note to Self says (the chats show their own). In every chat the caption starts with what was typed in the
/// chat's field, which Send then empties: a contact's chat keeps it as its draft, a group and Note to Self pass their
/// [field] (class B: a group's typed words stayed behind and went as a message of their own).
/// [markedUp]: the files are copies the person marked up and signed in Quick Look (D-220); the review says so.
Future<Object?> openSendReview(BuildContext context, ReviewTarget target, List<String> paths,
    {bool markedUp = false, TextEditingController? field}) async {
  if (paths.isEmpty) return null;
  final m = AppScope.read(context);
  final draft = switch (target) {
    ChatReview(:final linkId, :final thread) => m.draftTextOf(linkId, thread),
    _ => field?.text ?? '',
  };
  final review = SendReview(target, paths, caption: draft, markedUp: markedUp);
  final sent = await Navigator.of(context, rootNavigator: true).push<bool>(PageRouteBuilder<bool>(
    settings: const RouteSettings(name: sendReviewRouteName),
    transitionDuration: XMotion.normal,
    reverseTransitionDuration: XMotion.fast,
    pageBuilder: (_, _, _) => SendReviewPage(review),
    transitionsBuilder: (_, a, _, child) => SlideTransition(
      position: Tween(begin: const Offset(0, 1), end: Offset.zero).chain(CurveTween(curve: Curves.easeOutCubic)).animate(a),
      child: child,
    ),
  ));
  if (sent != true) {
    review.discard();
    return null;
  }
  final items = review.take();
  if (target case ChatReview(:final linkId, :final thread)) {
    m.setDraftText(linkId, thread, '');
  } else {
    field?.clear();
  }
  return sendReviewed(m, target, items, review.caption, voice: review.voice);
}

/// The review's route name.
const sendReviewRouteName = 'send-review';

/// Who the review sends to, as the chat's header names them.
String reviewRecipient(AppLocalizations l, AppModel m, ReviewTarget t) => switch (t) {
      ChatReview(:final linkId, :final thread) => switch (m.contactById(linkId)) {
          final c? => chatTitle(l, m, c, thread),
          null => '',
        },
      GroupReview(:final groupId) => m.groupById(groupId)?.name ?? '',
      NotesReview() => l.notesTitle,
    };

class SendReviewPage extends StatefulWidget {
  const SendReviewPage(this.review, {super.key});
  final SendReview review;

  @override
  State<SendReviewPage> createState() => _SendReviewPageState();
}

class _SendReviewPageState extends State<SendReviewPage> {
  late final PageController _pages = PageController(initialPage: widget.review.current);
  late final TextEditingController _caption = TextEditingController(text: widget.review.caption);
  final _strip = ScrollController();

  /// The large picture of each photo shown (path → its bytes), read once.
  final Map<String, Future<Uint8List?>> _large = {};

  bool _editing = false;

  /// The voice caption being recorded, made on the first press of the microphone.
  ComposerRecorder? _rec;
  final _slide = ValueNotifier<double>(0);

  /// "Hold to record" shows above the caption after a tap alone on the microphone, until this timer ends it.
  Timer? _holdHintTimer;

  SendReview get _r => widget.review;

  /// The recorder, in the chats that take voice messages (a contact's, Note to Self; a group has none) on a phone: the
  /// chat bar's button with voice only (a video message is a message of its own, never a caption, D-213).
  ComposerRecorder? _recorder() {
    if (_r.target is GroupReview) return null;
    final have = _rec;
    if (have != null) return have;
    final made = ComposerRecorder.forPhone(voiceNotes: PhoneComposerExtras.voice, onVoice: _sendVoice);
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

  /// A finished voice message is the review's Send: the photos, then the voice message under them.
  Future<void> _sendVoice(String path, VoiceTake take) async {
    if (!mounted || _r.closed) {
      VoiceFolder.instance?.discard(path);
      return;
    }
    _r.voice = (path, take);
    _send();
  }

  Future<void> _finishVoice() async {
    await _rec?.send();
  }

  @override
  void initState() {
    super.initState();
    _r.addListener(_changed);
    _caption.addListener(() => _r.caption = _caption.text);
    // More were picked, shared or pasted than one album holds: the first ones are here, and the review says so
    if (_r.leftOut > 0) WidgetsBinding.instance.addPostFrameCallback((_) => _sayLimit());
  }

  void _sayLimit() {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(key: const Key('review-limit'), content: Text(context.l.reviewLimit(albumMax))));
  }

  @override
  void dispose() {
    _r.removeListener(_changed);
    // Closed any other way than Send (✕, Back, the lock screen): nothing goes and no copy stays
    if (!_r.closed) _r.discard();
    // A take still being recorded is deleted with it
    _rec?.dispose();
    _slide.dispose();
    _holdHintTimer?.cancel();
    _pages.dispose();
    _caption.dispose();
    _strip.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (_r.items.isEmpty) {
      // The last one taken out: nothing to send
      Navigator.pop(context, false);
      return;
    }
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pages.hasClients && (_pages.page?.round() ?? -1) != _r.current) _pages.jumpToPage(_r.current);
    });
  }

  /// A tap in the strip shows that one at once (an animation through the others would select each on its way).
  void _show(int i) {
    _r.select(i);
    if (_pages.hasClients) _pages.jumpToPage(i);
  }

  Future<void> _addMore() async {
    final paths = await MediaManyPicker.pick(context.l.filesChooserSend);
    if (paths.isEmpty || !mounted) return;
    final first = _r.items.length;
    final left = _r.add(paths);
    if (left > 0) _sayLimit();
    if (_r.items.length > first) _show(first);
  }

  /// Crop and rotate, or drawing, on the photo shown: the edit becomes a new copy; the picked file is never written.
  Future<void> _edit(Future<Uint8List?> Function(BuildContext, String, {MediaClass? media}) open) async {
    if (_editing) return;
    final item = _r.items[_r.current];
    final l = context.l;
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() => _editing = true);
    try {
      final png = await open(context, item.path, media: item.media);
      if (png == null || !mounted) return;
      final copy = OutgoingStaging.instance?.stageBytes(png, editedName(item.name));
      if (copy == null) {
        messenger?.showSnackBar(SnackBar(content: Text(l.reviewEditFailed)));
        return;
      }
      _r.setEdited(item, copy);
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  void _send() => Navigator.pop(context, true);

  Future<Uint8List?> _largeOf(ReviewItem i) => _large[i.path] ??= loadOwnPhotoBytes(i.path, media: i.media);

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final items = _r.items;
    if (items.isEmpty) return const ColoredBox(color: Colors.black);
    final current = items[_r.current.clamp(0, items.length - 1)];
    final rec = _recorder();
    return Scaffold(
      key: const Key('review'),
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        child: Column(children: [
          _TopBar(recipient: reviewRecipient(l, m, _r.target), onClose: () => Navigator.pop(context, false)),
          Expanded(
            child: PhotoPager(
              pagesKey: const Key('review-pages'),
              controller: _pages,
              itemCount: items.length,
              onPageChanged: _r.select,
              itemBuilder: (context, i) => _Stage(items[i], large: _largeOf, markedUp: _r.markedUp),
            ),
          ),
          _Tools(
            photo: current.isPhoto,
            busy: _editing,
            onCrop: () => unawaited(_edit(showPhotoCrop)),
            onDraw: () => unawaited(_edit(showPhotoMarkup)),
          ),
          _Strip(
            items: items,
            current: _r.current,
            controller: _strip,
            onShow: _show,
            onRemove: _r.remove,
            onAdd: _r.canAdd ? () => unawaited(_addMore()) : null,
          ),
          if (rec?.phase == VoicePhase.holding) const VoiceLockHint(),
          if (_holdHintTimer != null && rec?.phase != VoicePhase.holding) const VoiceHoldHint(),
          _CaptionBar(
            controller: _caption,
            onSend: _send,
            rec: rec,
            slide: _slide,
            onFinishVoice: () => unawaited(_finishVoice()),
            onHint: _holdHint,
          ),
        ]),
      ),
    );
  }
}

/// ✕ on the left, who it goes to on the right.
class _TopBar extends StatelessWidget {
  const _TopBar({required this.recipient, required this.onClose});
  final String recipient;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 56,
        child: Row(children: [
          const SizedBox(width: 4),
          IconButton(
            key: const Key('review-close'),
            tooltip: context.l.commonClose,
            iconSize: 28,
            color: Colors.white,
            onPressed: onClose,
            icon: const Icon(Icons.close_rounded),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                decoration: BoxDecoration(color: const Color(0x33FFFFFF), borderRadius: BorderRadius.circular(18)),
                child: Text(
                  recipient,
                  key: const Key('review-recipient'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: XText.title.copyWith(color: Colors.white, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ),
          const SizedBox(width: 16),
        ]),
      );
}

/// One file large: a photo whole on the black, any other file as its name and size.
class _Stage extends StatelessWidget {
  const _Stage(this.item, {required this.large, this.markedUp = false});
  final ReviewItem item;
  final Future<Uint8List?> Function(ReviewItem) large;

  /// A copy marked up in Quick Look (D-220): said under its name.
  final bool markedUp;

  @override
  Widget build(BuildContext context) {
    if (!item.isPhoto) {
      final size = item.size;
      final video = item.media == MediaClass.video;
      final file = Center(
        key: Key('review-file-${item.id}'),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            // A document by what it holds and its title, never its format (D-220)
            Icon(video ? Icons.videocam_outlined : contentIcon(item.media, name: item.name), size: 72, color: Colors.white70),
            const SizedBox(height: 16),
            Text(fileTitle(item.name),
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: XText.title.copyWith(color: Colors.white)),
            if (size != null) ...[
              const SizedBox(height: 4),
              Text(fileSizeLabel(size), style: XText.body.copyWith(color: Colors.white60)),
            ],
            if (markedUp) ...[
              const SizedBox(height: 12),
              Text(context.l.reviewMarkedUpCopy,
                  key: const Key('review-marked-up'),
                  textAlign: TextAlign.center,
                  style: XText.body.copyWith(color: Colors.white70)),
            ],
          ]),
        ),
      );
      // A video is its first frame, Play and its length, as in the chat; its name only where the OS cannot open it
      if (!video) return file;
      return LocalVideoPreview(key: Key('review-video-${item.id}'), path: item.path, name: item.name, fallback: file);
    }
    return LayoutBuilder(builder: (context, box) {
      final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2;
      return FutureBuilder<Uint8List?>(
        // A new edit is a new path: read again
        key: ValueKey(item.path),
        future: large(item),
        builder: (context, s) {
          final bytes = s.data;
          if (bytes == null) {
            // Reading takes a moment: black until then, as the Photos app; a photo mark when there is nothing to show
            if (s.connectionState != ConnectionState.done) return const SizedBox.expand();
            return const Center(child: Icon(Icons.image_outlined, size: 56, color: Colors.white38));
          }
          return Center(
            child: Image(
              key: Key('review-photo-${item.id}'),
              image: ResizeImage(MemoryImage(bytes),
                  width: (box.maxWidth * dpr).round(),
                  height: (box.maxHeight * dpr).round(),
                  policy: ResizeImagePolicy.fit),
              fit: BoxFit.contain,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
            ),
          );
        },
      );
    });
  }
}

/// Crop and rotate, and drawing, for a photo.
class _Tools extends StatelessWidget {
  const _Tools({required this.photo, required this.busy, required this.onCrop, required this.onDraw});
  final bool photo;
  final bool busy;
  final VoidCallback onCrop;
  final VoidCallback onDraw;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    Widget tool(String key, String tip, IconData icon, VoidCallback onTap) => IconButton(
          key: Key(key),
          tooltip: tip,
          iconSize: 26,
          color: Colors.white,
          disabledColor: Colors.white24,
          constraints: const BoxConstraints(minWidth: 52, minHeight: 52),
          onPressed: photo && !busy ? onTap : null,
          icon: Icon(icon),
        );
    return SizedBox(
      height: 56,
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        tool('review-crop', l.reviewCrop, Icons.crop_rotate_rounded, onCrop),
        const SizedBox(width: 24),
        tool('review-draw', l.reviewDraw, Icons.draw_outlined, onDraw),
      ]),
    );
  }
}

/// Every file of the review in order; the one shown framed, with the trash that takes it out; Add more at the end.
class _Strip extends StatelessWidget {
  const _Strip(
      {required this.items,
      required this.current,
      required this.controller,
      required this.onShow,
      required this.onRemove,
      required this.onAdd});
  final List<ReviewItem> items;
  final int current;
  final ScrollController controller;
  final ValueChanged<int> onShow;
  final ValueChanged<ReviewItem> onRemove;
  final VoidCallback? onAdd;

  static const side = 56.0;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return SizedBox(
      height: side + 16,
      child: ListView(
        key: const Key('review-strip'),
        controller: controller,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        children: [
          for (final (i, item) in items.indexed)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: _Thumb(
                item,
                label: l.reviewItemLabel(i + 1, items.length),
                selected: i == current,
                onTap: () => onShow(i),
                onRemove: () => onRemove(item),
              ),
            ),
          if (onAdd != null)
            Tooltip(
              message: l.reviewAddMore,
              child: InkWell(
                key: const Key('review-add'),
                borderRadius: BorderRadius.circular(XRadius.m),
                onTap: onAdd,
                child: Container(
                  width: side,
                  height: side,
                  decoration: BoxDecoration(
                    color: const Color(0x26FFFFFF),
                    borderRadius: BorderRadius.circular(XRadius.m),
                  ),
                  child: const Icon(Icons.add_rounded, size: 30, color: Colors.white),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Thumb extends StatelessWidget {
  const _Thumb(this.item, {required this.label, required this.selected, required this.onTap, required this.onRemove});
  final ReviewItem item;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    const side = _Strip.side;
    final picture = item.isPhoto
        ? PhotoThumb.file(item.path,
            key: ValueKey(item.path),
            media: item.media,
            width: side,
            height: side,
            placeholder: (_, _) => const ColoredBox(color: Color(0x26FFFFFF)))
        : item.media == MediaClass.video
            ? LocalVideoPreview(
                key: ValueKey(item.path),
                path: item.path,
                name: item.name,
                thumb: true,
                fallback: const ColoredBox(
                    color: Color(0x26FFFFFF), child: Icon(Icons.videocam_outlined, color: Colors.white70)))
            : ColoredBox(
                color: const Color(0x26FFFFFF),
                child: Icon(contentIcon(item.media, name: item.name), color: Colors.white70));
    return Semantics(
      label: label,
      selected: selected,
      button: true,
      child: GestureDetector(
        key: Key('review-thumb-${item.id}'),
        onTap: selected ? null : onTap,
        child: Container(
          width: side,
          height: side,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(XRadius.m),
            border: Border.all(color: selected ? Colors.white : Colors.transparent, width: 2),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(XRadius.m - 2),
            child: Stack(fit: StackFit.expand, children: [
              picture,
              // The one shown: its trash, as Signal's strip has it
              if (selected)
                Material(
                  color: const Color(0x66000000),
                  child: InkWell(
                    key: const Key('review-remove'),
                    onTap: onRemove,
                    child: Tooltip(
                      message: context.l.composerAttachmentRemove,
                      child: const Icon(Icons.delete_outline_rounded, color: Colors.white, size: 26),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The caption and Send; while the caption is empty, the microphone beside Send ([rec], where voice messages go).
class _CaptionBar extends StatelessWidget {
  const _CaptionBar(
      {required this.controller,
      required this.onSend,
      required this.rec,
      required this.slide,
      required this.onFinishVoice,
      required this.onHint});
  final TextEditingController controller;
  final VoidCallback onSend;
  final ComposerRecorder? rec;
  final ValueNotifier<double> slide;
  final VoidCallback onFinishVoice;
  final VoidCallback onHint;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) => _build(context, value.text.trim().isEmpty),
      );

  Widget _build(BuildContext context, bool empty) {
    final l = context.l;
    final r = rec;
    // The microphone keeps its element from rest to recording (the finger is on it): one key in one row
    Widget mic(ComposerRecorder r) =>
        VoiceMicButton(key: const Key('review-mic'), rec: r, slide: slide, onHint: onHint, color: Colors.white);
    if (r != null && r.phase != VoicePhase.idle) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
        child: Row(children: [
          // The chat bar's recording strip, on the chat bar's own surface
          Expanded(
            child: Container(
              key: const Key('review-voice-strip'),
              height: 48,
              decoration: BoxDecoration(
                color: XColors.bg2,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: XColors.line),
              ),
              child: RecordStrip(rec: r, slide: slide),
            ),
          ),
          const SizedBox(width: 8),
          if (r.phase == VoicePhase.holding) mic(r) else VoiceSendButton(video: r.isVideo, onPressed: onFinishVoice),
        ]),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Expanded(
          child: TextField(
            key: const Key('review-caption'),
            controller: controller,
            minLines: 1,
            maxLines: 5,
            textCapitalization: TextCapitalization.sentences,
            keyboardAppearance: Brightness.dark,
            cursorColor: Colors.white,
            style: XText.body.copyWith(color: Colors.white, fontSize: XType.h3),
            decoration: InputDecoration(
              hintText: l.reviewCaptionHint,
              hintStyle: XText.body.copyWith(color: Colors.white54, fontSize: XType.h3),
              filled: true,
              fillColor: const Color(0x26FFFFFF),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
            ),
          ),
        ),
        if (r != null && empty) ...[const SizedBox(width: 4), mic(r)],
        const SizedBox(width: 8),
        IconButton(
          key: const Key('review-send'),
          tooltip: l.reviewSend,
          onPressed: onSend,
          style: XButtons.primary().copyWith(
            shape: const WidgetStatePropertyAll(CircleBorder()),
            minimumSize: const WidgetStatePropertyAll(Size(48, 48)),
            padding: const WidgetStatePropertyAll(EdgeInsets.zero),
          ),
          icon: Icon(Icons.arrow_upward_rounded, size: 24, color: XColors.onAccent),
        ),
      ]),
    );
  }
}
