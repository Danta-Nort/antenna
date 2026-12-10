// SPDX-License-Identifier: AGPL-3.0-only
// A caption under its photos (T-29): the text sent right after an album (`captionFollows`, state/media.dart) is drawn
// directly under it, on both sides and in every chat (one-to-one, Support, agents' chats, groups, Note to Self), as
// messengers draw a photo's caption. Its width (T-43): as wide as its words, up to the widest bubble of the chat, and
// never narrower than the photos; the photos stand at the outer edge of the pair (mine at the right, theirs at the
// left), the caption's edge in line with theirs. A one-sentence caption under a narrow portrait photo used to take
// exactly the photo's width and wrap into a column of a word per line. The caption stays its own message: its bubble
// keeps its delivery mark, its reactions and its menu. A voice message is a caption by the same rule (owner,
// 2026-12-04: a photo with a voice message showed as a lone photo and a separate voice bubble): the send review and
// the chat's bar send it right after the photos, and it is drawn under them at least [voiceCaptionMin] wide
// ([VoiceCaption]).
//
// Prior art: iMessage draws a photo's text as a bubble of its own under the photo, sized by its words and standing at
// the sender's edge. Telegram and WhatsApp keep the caption inside the photo's bubble and never wrap a sentence word by
// word under a narrow photo: the bubble keeps a width of its own for the words (Telegram), or every photo stands in
// one wide frame (WhatsApp). We keep iMessage's own bubble (the caption is a message of its own here) with the words
// deciding its width, the photos being the least.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../protocol/x_control.dart';
import '../../state/app_model.dart' show ChatEntry;
import '../app_scope.dart';
import 'chat_media.dart';
import 'chat_view.dart' show FileRow;
import 'message_marks.dart' show MessageMeta;
import 'reactions.dart';
import 'voice_bubble.dart';

/// [media] (an album or one photo) with [caption] under it, at the group's outer edge.
///
/// A text caption ([fitWords]) is as wide as its words, up to the row's width less [captionInset] (the room a plain
/// bubble of the same chat keeps beside it, so a caption is never wider than the widest plain bubble), and never
/// narrower than the media. A caption that cannot be measured by its words (a voice message, laid out by its width)
/// is as wide as the media and at least [captionMin]. When the caption is wider than the media, the media stands at
/// the outer edge.
class CaptionedMedia extends StatelessWidget {
  const CaptionedMedia(
      {super.key,
      required this.media,
      required this.caption,
      required this.outgoing,
      this.captionMin = 0,
      this.fitWords = false,
      this.captionInset = 0});
  final Widget media;
  final Widget caption;
  final bool outgoing;
  final double captionMin;

  /// The caption is a text: its width comes from its words (its intrinsic width).
  final bool fitWords;

  /// How much narrower than its row the widest plain bubble of this chat is.
  final double captionInset;

  @override
  Widget build(BuildContext context) => Align(
        alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
        child: _MediaThenCaption(
            key: const Key('album-caption'),
            captionMin: captionMin,
            fitWords: fitWords,
            captionInset: captionInset,
            end: outgoing,
            children: [media, caption]),
      );
}

/// Lays out the media at the width it takes, then the caption under it at the width its words ask for, at least the
/// media's. (The album measures itself with a `LayoutBuilder`, which cannot answer an intrinsic width, so
/// `IntrinsicWidth` cannot do this for the pair; the caption's text can answer one.)
class _MediaThenCaption extends MultiChildRenderObjectWidget {
  const _MediaThenCaption(
      {super.key,
      required this.captionMin,
      required this.fitWords,
      required this.captionInset,
      required this.end,
      required super.children});
  final double captionMin;
  final bool fitWords;
  final double captionInset;
  final bool end;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMediaThenCaption(captionMin, end, fitWords, captionInset);

  @override
  void updateRenderObject(BuildContext context, _RenderMediaThenCaption renderObject) => renderObject
    ..captionMin = captionMin
    ..fitWords = fitWords
    ..captionInset = captionInset
    ..end = end;
}

class _CaptionParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderMediaThenCaption extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CaptionParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CaptionParentData> {
  _RenderMediaThenCaption(this._captionMin, this._end, this._fitWords, this._captionInset);

  double _captionMin;
  set captionMin(double v) {
    if (v == _captionMin) return;
    _captionMin = v;
    markNeedsLayout();
  }

  bool _fitWords;
  set fitWords(bool v) {
    if (v == _fitWords) return;
    _fitWords = v;
    markNeedsLayout();
  }

  double _captionInset;
  set captionInset(double v) {
    if (v == _captionInset) return;
    _captionInset = v;
    markNeedsLayout();
  }

  /// The media stands at the end (mine) when the caption is wider than it.
  bool _end;
  set end(bool v) {
    if (v == _end) return;
    _end = v;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CaptionParentData) child.parentData = _CaptionParentData();
  }

  @override
  void performLayout() {
    final media = firstChild!;
    final caption = childAfter(media)!;
    media.layout(constraints.loosen(), parentUsesSize: true);
    var width = math.max(media.size.width, _captionMin);
    if (_fitWords) {
      // max(media, min(words, widest bubble)): the caption's bubble caps its own words at the bubble's widest
      final widest = math.max(0.0, constraints.maxWidth - _captionInset);
      width = math.max(width, math.min(caption.getMaxIntrinsicWidth(double.infinity), widest));
    }
    width = math.min(width, constraints.maxWidth);
    caption.layout(BoxConstraints(minWidth: width, maxWidth: width), parentUsesSize: true);
    (media.parentData! as _CaptionParentData).offset =
        Offset(_end ? math.max(0.0, width - media.size.width) : 0, 0);
    (caption.parentData! as _CaptionParentData).offset = Offset(0, media.size.height);
    size = constraints.constrain(Size(math.max(width, caption.size.width), media.size.height + caption.size.height));
  }

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// The narrowest a voice message stands under photos: its play button, a waveform and its length.
const voiceCaptionMin = 220.0;

/// Voice message [f] (the message [entry]) as the caption of the photos above it: as wide as the album, its top corners
/// meeting them, its reactions under it. Where this device plays no voice messages (a computer), or the gate keeps it a
/// file, the file as the chat shows it on its own ([FileRow]), in the same place.
class VoiceCaption extends StatelessWidget {
  const VoiceCaption(this.f, {super.key, required this.entry, required this.linkId});
  final FileInfo f;
  final ChatEntry entry;
  final String linkId;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final voice = fileLookOf(m, f) == FileLook.voice;
    return LayoutBuilder(builder: (context, box) {
      final width = box.maxWidth.isFinite ? box.maxWidth : 280.0;
      return Padding(
        key: Key('voice-caption-${entry.id}'),
        padding: const EdgeInsets.only(top: 2),
        child: Column(
          crossAxisAlignment: entry.outgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // Anything else is the file as the chat shows it on its own (its row, or its card with the decision)
            // Its time and delivery are the album's, in the voice message's corner (T-36)
            if (voice)
              ChatVoice(f,
                  maxWidth: width,
                  caption: true,
                  meta: MessageMeta.of(entry.id, entry.at,
                      mine: entry.outgoing, delivery: entry.delivery, edited: entry.editedMs != null))
            else
              FileRow(f, outgoing: entry.outgoing, entry: entry),
            if (entry.reactions.isNotEmpty) ReactionPills(linkId: linkId, e: entry),
          ],
        ),
      );
    });
  }
}
