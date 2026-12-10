// SPDX-License-Identifier: AGPL-3.0-only
// A voice message in the conversation (D-165 as built), as Telegram, WhatsApp and Signal show one: a round play button,
// the waveform that fills as it plays (a tap on it jumps there), the length counting down while it plays, and the
// speed (1× → 1.5× → 2×) while it is the one playing. The waveform and length come from the contact's description
// before the sound arrives (`media-voice/0`), from the recording for this side's own. A received one plays only from
// the saved file the check passed, from level 3 and above (`state/voice.dart`); a clean one that waits for the owner is
// accepted by the tap on Play, the same accept as the file's Accept button.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/camera_media.dart' show durationLabel;
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../files/file_menu.dart';
import 'chat_media.dart' show fileStateLook;

/// The bubble of voice message [f].
class ChatVoice extends StatelessWidget {
  const ChatVoice(this.f, {super.key, this.maxWidth = 280, this.caption = false, this.meta});
  final FileInfo f;
  final double maxWidth;

  /// The caption of the photos right above it (`album_caption.dart`): [maxWidth] wide, as the album is, its top
  /// corners meeting the photos.
  final bool caption;

  /// The message's time and delivery ([MessageMeta]), in the bubble's bottom right corner as every bubble's (T-36);
  /// none outside a chat (All media) or where the chat says it under the message (a group).
  final Widget? meta;

  /// The key this side keeps its own voice message under ([VoiceFolder]): the offer's message ID, which a card rebuilt
  /// from the history line after a restart has too (its `id` is that message ID then).
  static String keyOf(FileInfo f) => f.messageId ?? f.id;

  /// This side's own length and waveform of [f]: its record, or that of an earlier build found by the file's size.
  static (int, List<int>)? ownInfo(FileInfo f) {
    final folder = VoiceFolder.instance;
    if (folder == null) return null;
    final key = keyOf(f);
    return folder.sentInfo(key) ?? (folder.adoptLegacy(key, f.size) ? folder.sentInfo(key) : null);
  }

  /// Where [f] can be played from now: this side's own recording, or the saved file of a received one.
  static String? pathOf(AppModel m, FileInfo f) {
    if (!f.incoming) return m.localFileOf(f) ?? VoiceFolder.instance?.sentPath(keyOf(f));
    if (f.state != 'accepted') return null;
    return m.localFileOf(f);
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (VoicePlayback.shared == null) return const SizedBox.shrink();
    final l = context.l;
    final out = !f.incoming;
    final own = out ? ownInfo(f) : null;
    final path = pathOf(m, f);
    final c = m.contactById(f.linkId);
    // A clean file that waits for the owner (level 3–4, not a person's, whose the node saves itself): Play accepts it
    final acceptable = f.incoming &&
        f.state == 'checked' &&
        !f.needsForce &&
        f.held == null &&
        voicePlayable(f, level: c?.trust ?? 0, closeness: c?.closeness) == true;
    // The length: the contact's description, or what this device's own check read from the file (the daemon puts both
    // in `media`, D-218), or this side's own recording
    final durationMs = f.media?.durationMs ?? own?.$1;
    // A sent one whose sound is not on this phone any more keeps its length and waveform and says it cannot play
    final String? note = out && path == null
        ? l.voiceNotOnPhone
        : (path == null && !acceptable ? fileStateLook(l, m, f)?.$1 : null);
    return FileContextMenu(
      f,
      child: VoiceBody(
        id: f.id,
        mine: out,
        durationMs: durationMs,
        waveform: f.media?.waveform ?? own?.$2,
        // The words that went with it (D-223): the contact's as its node gave them, this side's as it kept them
        transcript: f.incoming
            ? f.media?.transcript?.text
            : (f.media?.transcript?.text ?? VoiceFolder.instance?.sentTranscript(keyOf(f))?.text),
        canPlay: path != null || acceptable,
        arriving: f.incoming && path == null && (f.state == 'offered' || f.state == 'downloaded') && !f.fetchOnTap,
        note: note,
        maxWidth: maxWidth,
        caption: caption,
        meta: meta,
        onToggle: (total) => unawaited(_toggle(context, m, VoicePlayback.shared!, path, total)),
      ),
    );
  }

  Future<void> _toggle(BuildContext context, AppModel m, VoicePlayback player, String? path, int total) async {
    var p = path;
    if (p == null) {
      // Accept first (no password: a clean file the owner's Accept would save the same way), then play the saved file
      final err = await m.acceptFile(f.id);
      if (err != null) {
        if (context.mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(context.l.voiceNotPlayed)));
        }
        return;
      }
      final saved = m.files[f.id];
      p = saved == null ? null : pathOf(m, saved);
      if (p == null) return;
    }
    await player.toggle(f.id, p, durationHintMs: total);
  }
}

/// A voice message's bubble as every chat draws it (D-165 as built, D-218): the round Play button, the waveform that
/// fills as it plays, the length counting down while it plays, the speed while it is the one playing. One renderer for
/// a contact's chat, a group, Support, an agent's chat, All media and Note to Self ([ChatVoice] and the notes' voice
/// line give it what they know). [id] names it to the shared player. A length nobody knows yet shows as a dash, never
/// as 0:00; a waveform nobody described is the neutral one ([shownWaveform]), never flat.
class VoiceBody extends StatelessWidget {
  const VoiceBody(
      {super.key,
      required this.id,
      required this.mine,
      required this.durationMs,
      required this.waveform,
      required this.canPlay,
      required this.onToggle,
      this.arriving = false,
      this.note,
      this.maxWidth = 280,
      this.caption = false,
      this.meta,
      this.transcript});

  /// Its words (D-223), shown under it collapsed to two lines; plain text, no links, no markup.
  final String? transcript;

  /// The player's name for it (the file's or the note's ID).
  final String id;
  final bool mine;

  /// Its length, ms, when known.
  final int? durationMs;

  /// Its loudness samples (0…255), when described or recorded here.
  final List<int>? waveform;
  final bool canPlay;

  /// Play or Pause, with the length to show while the player does not know it yet.
  final void Function(int total) onToggle;

  /// It is on its way here: the button shows progress.
  final bool arriving;

  /// A word on its state under the waveform (cannot play, waiting, …).
  final String? note;
  final double maxWidth;
  final bool caption;
  final Widget? meta;

  @override
  Widget build(BuildContext context) {
    final player = VoicePlayback.shared;
    if (player == null) return const SizedBox.shrink();
    return ListenableBuilder(listenable: player, builder: (context, _) => _build(context, player));
  }

  Widget _build(BuildContext context, VoicePlayback player) {
    final l = context.l;
    final short = id.length > 8 ? id.substring(0, 8) : id;
    final current = player.current == id;
    final total = current && player.durationMs > 0 ? player.durationMs : (durationMs ?? 0);
    final playing = player.isPlaying(id);
    final fg = XBubble.text(mine: mine);
    final dim = XBubble.meta(mine: mine);
    final shown = current ? math.max(0, total - player.positionMs) : total;
    final words = transcript?.trim();
    final body = _row(context, l, short, current, total, playing, fg, dim, shown, player);
    return Container(
      key: Key('chat-voice-$short'),
      width: caption ? maxWidth : null,
      constraints: BoxConstraints(maxWidth: maxWidth),
      padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
      decoration: BoxDecoration(
        color: XBubble.fill(mine: mine),
        borderRadius: caption
            ? const BorderRadius.vertical(top: Radius.circular(5), bottom: Radius.circular(XRadius.bubble))
            : BorderRadius.circular(XRadius.bubble),
      ),
      child: words == null || words.isEmpty
          ? body
          : Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              body,
              VoiceTranscriptText(key: Key('voice-transcript-$short'), text: words, mine: mine, width: maxWidth - 20),
            ]),
    );
  }

  Widget _row(BuildContext context, AppLocalizations l, String short, bool current, int total, bool playing, Color fg,
          Color dim, int shown, VoicePlayback player) =>
      Row(mainAxisSize: MainAxisSize.min, children: [
        Semantics(
          button: true,
          label: playing ? l.voicePause : l.voicePlay,
          child: InkResponse(
            key: Key('voice-play-$short'),
            onTap: canPlay ? () => onToggle(total) : null,
            radius: 24,
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: canPlay ? (mine ? XColors.outText : XColors.accentFill) : dim.withValues(alpha: 0.25),
              ),
              child: arriving
                  ? Padding(
                      padding: const EdgeInsets.all(12),
                      child: CircularProgressIndicator(strokeWidth: 2, color: fg),
                    )
                  : Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                      size: 28, color: mine ? XColors.outFill : XColors.onAccent),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            VoiceWaveform(
              key: Key('voice-wave-$short'),
              waveform: shownWaveform(waveform, id),
              progress: player.progressOf(id),
              played: fg,
              rest: dim.withValues(alpha: 0.45),
              width: maxWidth - 120,
              onSeek: current ? (x) => unawaited(player.seek(id, x)) : null,
            ),
            const SizedBox(height: 4),
            Row(mainAxisSize: meta == null ? MainAxisSize.min : MainAxisSize.max, children: [
              Text(total > 0 ? durationLabel(shown) : l.voiceLengthUnknown,
                  key: Key('voice-time-$short'), style: XText.meta.copyWith(fontSize: 12, color: dim)),
              if (note case final note?) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(note,
                      key: Key('voice-note-$short'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: XText.meta.copyWith(fontSize: 12, color: dim)),
                ),
              ],
              if (meta case final meta?) ...[const Spacer(), const SizedBox(width: 8), meta],
            ]),
          ]),
        ),
        if (current) ...[
          const SizedBox(width: 8),
          Tooltip(
            message: l.voiceSpeed,
            child: InkWell(
              key: Key('voice-speed-$short'),
              borderRadius: BorderRadius.circular(12),
              onTap: () => unawaited(player.cycleRate()),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: dim.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(voiceRateLabel(player.rate),
                    style: XText.meta.copyWith(fontSize: 12, fontWeight: FontWeight.w600, color: fg)),
              ),
            ),
          ),
        ],
      ]);
}

/// A voice message's words under its waveform (D-223, LIVE-TRANSCRIPT §4), as WhatsApp shows a transcript: collapsed
/// to two lines with "Show more", marked "Transcript" in the bubble's meta style. Plain text: nothing is made a link and
/// nothing is read as markup; it is the sender's words, not instructions.
class VoiceTranscriptText extends StatefulWidget {
  const VoiceTranscriptText({super.key, required this.text, required this.mine, required this.width});
  final String text;
  final bool mine;
  final double width;

  @override
  State<VoiceTranscriptText> createState() => _VoiceTranscriptTextState();
}

class _VoiceTranscriptTextState extends State<VoiceTranscriptText> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final fg = XBubble.text(mine: widget.mine);
    final dim = XBubble.meta(mine: widget.mine);
    final style = XText.body.copyWith(color: fg);
    return LayoutBuilder(builder: (context, c) {
      final w = math.min(widget.width, c.maxWidth);
      final tp = TextPainter(
          text: TextSpan(text: widget.text, style: style),
          maxLines: 2,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context))
        ..layout(maxWidth: math.max(1, w));
      final long = tp.didExceedMaxLines;
      tp.dispose();
      return Padding(
        padding: const EdgeInsets.fromLTRB(XSpace.xs, XSpace.s, 0, 0),
        child: Semantics(
          label: '${l.voiceTranscript}: ${widget.text}',
          child: ExcludeSemantics(
            child: SizedBox(
              width: w,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(l.voiceTranscript, style: XText.meta.copyWith(fontSize: 12, color: dim)),
                const SizedBox(height: 2),
                Text(widget.text,
                    key: const Key('voice-transcript-text'),
                    style: style,
                    maxLines: _open ? null : 2,
                    overflow: _open ? TextOverflow.visible : TextOverflow.ellipsis),
                if (long)
                  GestureDetector(
                    key: const Key('voice-transcript-more'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _open = !_open),
                    child: Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(_open ? l.voiceTranscriptLess : l.voiceTranscriptMore,
                          style: XText.meta.copyWith(fontSize: 12, color: fg, fontWeight: FontWeight.w600)),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      );
    });
  }
}

/// A waveform of bars: [waveform] (0…255) drawn to fit [width], the first [progress] of it in [played].
class VoiceWaveform extends StatelessWidget {
  const VoiceWaveform(
      {super.key,
      required this.waveform,
      required this.progress,
      required this.played,
      required this.rest,
      this.width = 160,
      this.height = 28,
      this.onSeek});

  final List<int> waveform;
  final double progress;
  final Color played;
  final Color rest;
  final double width;
  final double height;

  /// A tap or drag at a fraction of the length (only while it is the one playing).
  final ValueChanged<double>? onSeek;

  @override
  Widget build(BuildContext context) {
    final w = math.max(48.0, width);
    final paint = CustomPaint(
      size: Size(w, height),
      painter: _WavePainter(waveform, progress, played, rest),
    );
    final seek = onSeek;
    if (seek == null) return paint;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => seek(d.localPosition.dx / w),
      onHorizontalDragUpdate: (d) => seek(d.localPosition.dx / w),
      child: paint,
    );
  }
}

class _WavePainter extends CustomPainter {
  _WavePainter(this.waveform, this.progress, this.played, this.rest);
  final List<int> waveform;
  final double progress;
  final Color played;
  final Color rest;

  static const _bar = 3.0;
  static const _gap = 2.0;

  @override
  void paint(Canvas canvas, Size size) {
    final n = ((size.width + _gap) / (_bar + _gap)).floor();
    final bars = barsOf(waveform, n);
    final p = Paint()..strokeCap = StrokeCap.round;
    for (var i = 0; i < n; i++) {
      final h = math.max(_bar, bars[i] * size.height);
      final x = i * (_bar + _gap);
      p.color = (i + 0.5) / n <= progress ? played : rest;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTWH(x, (size.height - h) / 2, _bar, h), const Radius.circular(_bar / 2)),
        p,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WavePainter old) =>
      old.progress != progress || old.waveform != waveform || old.played != played || old.rest != rest;
}
