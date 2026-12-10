// SPDX-License-Identifier: AGPL-3.0-only
// Recording a call with everyone's consent (D-176, CONTROL §43): what the screens show. In the call: the indicator
// that stays as long as it records (on both sides, with Stop), "waiting for an answer", the question on the asked side
// in one plain paragraph, short notes, and "the other person is recording the screen". After the call: the choice to
// send or not, with the all-or-nothing rule said before Send. In the chat: the recording's state, and once everyone
// sent, the video, the separate tracks for an editor, and Delete. The daemon decides everything; these only ask it.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../host/media_show.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/recording.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../files/file_card.dart';
import '../widgets/contact_name.dart';
import '../widgets/x_buttons.dart';

const _red = Color(0xFFE5484D);

/// The name of a recording's contact as the person sees it (D-185), never its placeholder label.
String _nameOf(AppLocalizations l, AppModel m, String linkId, String label) => switch (m.contactById(linkId)) {
      final c? => contactName(l, c),
      null => label,
    };

/// `m:ss` (or `h:mm:ss`) of a running recording.
String recordClock(Duration d) {
  final s = d.inSeconds < 0 ? 0 : d.inSeconds;
  String two(int v) => v.toString().padLeft(2, '0');
  return s >= 3600 ? '${s ~/ 3600}:${two(s ~/ 60 % 60)}:${two(s % 60)}' : '${s ~/ 60}:${two(s % 60)}';
}

/// The recording's pill at the top of the call screen, on both sides for as long as it records (RECORDING §1.2): a red
/// dot, "Recording" and the time, and Stop, which stops it for everyone. While this side's ask waits: "Asking …" and
/// Cancel; on the asked side after its yes, "Waiting for an answer…". Its own one-second tick moves the time (a const
/// widget is not rebuilt by the call screen's).
class RecordIndicator extends StatefulWidget {
  const RecordIndicator({super.key});

  @override
  State<RecordIndicator> createState() => _RecordIndicatorState();
}

class _RecordIndicatorState extends State<RecordIndicator> {
  Timer? _tick;

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  /// Ticks only while a recording runs.
  void _ticking(bool on) {
    if (on && _tick == null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!on && _tick != null) {
      _tick!.cancel();
      _tick = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final r = m.liveRecording;
    final l = context.l;
    _ticking(r?.phase == RecordPhase.recording);
    if (r == null) return const SizedBox.shrink();
    if (r.phase == RecordPhase.asking && r.byMe) {
      return _Pill(
        key: const Key('record-asking'),
        lead: const SizedBox(
            width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white70)),
        text: l.recordAskingName(_nameOf(l, m, r.linkId, r.contact)),
        action: _PillButton(key: const Key('record-cancel'), label: l.commonCancel, onTap: m.stopRecording),
      );
    }
    if (r.phase == RecordPhase.asking && r.answered == true) {
      return _Pill(key: const Key('record-asking'), lead: const _Dot(Colors.white70), text: l.recordAsking);
    }
    if (r.phase != RecordPhase.recording) return const SizedBox.shrink();
    final left = m.recordMinutesLeft;
    final since = r.startedMs == null
        ? Duration.zero
        : Duration(milliseconds: DateTime.now().millisecondsSinceEpoch - r.startedMs!);
    return _Pill(
      key: const Key('record-indicator'),
      lead: const _Dot(_red),
      text: left != null && left < 30 ? l.recordOnLeft(left) : l.recordOn,
      time: recordClock(since),
      action: _PillButton(key: const Key('record-stop'), label: l.recordStop, onTap: m.stopRecording),
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          boxShadow: [if (color == _red) BoxShadow(color: _red.withValues(alpha: 0.6), blurRadius: 6)],
        ),
      );
}

class _Pill extends StatelessWidget {
  const _Pill({super.key, required this.lead, required this.text, this.time, this.action});
  final Widget lead;
  final String text;
  final String? time;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        label: time == null ? text : '$text $time',
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              constraints: const BoxConstraints(minHeight: 40),
              padding: EdgeInsets.fromLTRB(16, 4, action == null ? 16 : 4, 4),
              color: Colors.black.withValues(alpha: 0.5),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                lead,
                const SizedBox(width: XSpace.s),
                Flexible(
                  child: Text(text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: XType.h3, fontWeight: FontWeight.w600)),
                ),
                if (time != null) ...[
                  const SizedBox(width: 8),
                  Text(time!,
                      key: const Key('record-time'),
                      style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.8),
                          fontSize: XType.h3,
                          fontFeatures: const [FontFeature.tabularFigures()])),
                ],
                if (action != null) ...[const SizedBox(width: XSpace.s), action!],
              ]),
            ),
          ),
        ),
      );
}

class _PillButton extends StatelessWidget {
  const _PillButton({super.key, required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white.withValues(alpha: 0.18),
        shape: const StadiumBorder(),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text(label, style: const TextStyle(color: Colors.white, fontSize: XType.h3, fontWeight: FontWeight.w600)),
          ),
        ),
      );
}

/// A short note of the call screen, and "the other person is recording the screen".
class RecordNotes extends StatelessWidget {
  const RecordNotes({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final c = m.activeCall;
    final l = context.l;
    final name = c == null ? '' : _nameOf(l, m, c.linkId, c.contact);
    final lines = <String>[
      if (c?.id != null && m.contactCapturesScreen.contains(c!.id)) l.recordContactScreen(name),
      if (m.recordNotice case final n?) _note(l, n, name),
    ];
    if (lines.isEmpty) return const SizedBox.shrink();
    return Column(mainAxisSize: MainAxisSize.min, children: [
      for (final t in lines)
        Padding(
          padding: const EdgeInsets.only(top: XSpace.s),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(14)),
            child: Text(t,
                key: const Key('record-note'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: XType.body)),
          ),
        ),
    ]);
  }

  static String _note(AppLocalizations l, RecordNotice n, String name) => switch (n) {
        RecordNotice.declined => l.recordNoticeDeclined(name),
        RecordNotice.cannot => l.recordNoticeCannot,
        RecordNotice.noAnswer => l.recordNoticeNoAnswer,
        RecordNotice.withdrawn => l.recordNoticeWithdrawn,
        RecordNotice.noSpace => l.recordNoticeNoSpace,
        RecordNotice.failed => l.recordNoticeFailed,
        RecordNotice.stoppedByContact => l.recordNoticeStopped,
        RecordNotice.unavailableHere => l.recordNoticeUnavailableHere(name),
        RecordNotice.full => l.recordNoticeFull,
        RecordNotice.broke => l.recordNoticeBroke,
      };
}

/// The question on the asked side, one clear moment over the call: who asks, exactly what would be recorded (the
/// voice, and in a video call the camera, each on its own line), where, the rule after the call, and two big answers.
/// A thin line runs down the 60 s the answer may take (no answer is a no, PROTOCOL §26.8).
class RecordQuestion extends StatelessWidget {
  const RecordQuestion({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final q = m.recordQuestion;
    final c = m.activeCall;
    if (q == null || c == null) return const SizedBox.shrink();
    final l = context.l;
    final name = _nameOf(l, m, c.linkId, c.contact);
    final now = DateTime.now().millisecondsSinceEpoch;
    // In whole seconds, as the call screen's one-second tick redraws it
    final left = q.untilMs == null ? null : ((q.untilMs! - now) ~/ 1000 / 60).clamp(0.0, 1.0);
    const white = Colors.white;
    final dim = white.withValues(alpha: 0.72);
    Widget kind(Key key, IconData icon, String label) => Container(
          key: key,
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          decoration: BoxDecoration(color: white.withValues(alpha: 0.09), borderRadius: BorderRadius.circular(14)),
          child: Row(children: [
            Icon(icon, color: white, size: 22),
            const SizedBox(width: 12),
            Expanded(child: Text(label, style: const TextStyle(color: white, fontSize: 16, fontWeight: FontWeight.w600))),
          ]),
        );
    return Semantics(
      container: true,
      liveRegion: true,
      child: ClipRRect(
        key: const Key('record-question'),
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: Container(
            color: const Color(0xFF15171C).withValues(alpha: 0.82),
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(color: _red.withValues(alpha: 0.18), shape: BoxShape.circle),
                  child: const Center(child: _Dot(_red)),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(l.recordAskTitle(name),
                      style: const TextStyle(color: white, fontSize: XType.h2, fontWeight: FontWeight.w700, height: 1.25)),
                ),
              ]),
              const SizedBox(height: 8),
              kind(const Key('record-kind-voice'), Icons.mic_rounded, l.recordKindVoice),
              if (q.video) kind(const Key('record-kind-video'), Icons.videocam_rounded, l.recordKindCamera),
              const SizedBox(height: 12),
              Text(l.recordAskHere(m.phone ? 'phone' : 'computer'), style: TextStyle(color: dim, fontSize: 14, height: 1.35)),
              const SizedBox(height: 4),
              Text(l.recordAskAfter, style: TextStyle(color: dim, fontSize: 14, height: 1.35)),
              const SizedBox(height: 16),
              Row(children: [
                Expanded(
                  child: _BigButton(
                    key: const Key('record-deny'),
                    label: l.recordDeny,
                    fill: white.withValues(alpha: 0.16),
                    ink: white,
                    onTap: () => m.answerRecording(false),
                  ),
                ),
                const SizedBox(width: XSpace.s),
                Expanded(
                  child: _BigButton(
                    key: const Key('record-allow'),
                    label: l.recordAllow,
                    fill: white,
                    ink: Colors.black,
                    onTap: () => m.answerRecording(true),
                  ),
                ),
              ]),
              if (left != null) ...[
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    key: const Key('record-ask-time'),
                    value: left,
                    minHeight: 3,
                    color: white.withValues(alpha: 0.5),
                    backgroundColor: white.withValues(alpha: 0.1),
                  ),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

class _BigButton extends StatelessWidget {
  const _BigButton({super.key, required this.label, required this.fill, required this.ink, required this.onTap});
  final String label;
  final Color fill;
  final Color ink;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: fill,
        shape: const StadiumBorder(),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: SizedBox(
            height: 50,
            child: Center(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: ink, fontSize: XType.h3, fontWeight: FontWeight.w600)),
            ),
          ),
        ),
      );
}

/// How long and how big this device's own recording is (its files in `mine/`).
(Duration, int) ownRecordingSize(RecordingInfo r) {
  final ms = (r.stoppedMs ?? 0) - (r.startedMs ?? 0);
  var bytes = 0;
  final dir = r.dir;
  if (dir != null) {
    for (final name in const ['video.mov', 'audio.m4a', 'timing.json']) {
      final f = File('$dir/mine/$name');
      if (f.existsSync()) bytes += f.lengthSync();
    }
  }
  return (Duration(milliseconds: ms < 0 ? 0 : ms), bytes);
}


/// After the call: send this device's recording, or not. One moment, nothing else on screen: what was recorded (its
/// length and size), the all-or-nothing rule in its own box before the buttons, then Send my recording and Don't send.
/// On a phone it rises from the bottom like the system's sheets; on a computer it sits in the middle.
class RecordChoiceSheet extends StatelessWidget {
  const RecordChoiceSheet(this.r, {super.key});
  final RecordingInfo r;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final (len, bytes) = ownRecordingSize(r);
    final days = r.untilMs == null
        ? 7
        : ((r.untilMs! - DateTime.now().millisecondsSinceEpoch) / Duration.millisecondsPerDay).ceil().clamp(1, 7);
    final phone = m.phone;
    final name = _nameOf(l, m, r.linkId, r.contact);
    final card = Material(
      key: const Key('record-choice'),
      color: XColors.bg1,
      borderRadius: phone
          ? const BorderRadius.vertical(top: Radius.circular(28))
          : BorderRadius.circular(XRadius.xxl),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Center(
              child: Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(color: _red.withValues(alpha: 0.12), shape: BoxShape.circle),
                child: Icon(r.video ? Icons.videocam_rounded : Icons.mic_rounded, color: _red, size: 28),
              ),
            ),
            const SizedBox(height: 16),
            Text(l.recordChoiceTitle(name), textAlign: TextAlign.center, style: XText.h2),
            const SizedBox(height: 8),
            Text(l.recordChoiceYours(recordClock(len), fileSizeLabel(bytes)),
                key: const Key('record-choice-size'),
                textAlign: TextAlign.center,
                style: XText.body.copyWith(color: XColors.textDim)),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: XColors.bg2, borderRadius: BorderRadius.circular(XRadius.xl)),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.group_outlined, size: 22, color: XColors.text),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(l.recordChoiceRule, style: XText.body.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    Text(l.recordChoiceNoRecall, style: XText.meta.copyWith(color: XColors.textDim)),
                    const SizedBox(height: 2),
                    Text(l.recordChoiceDeadline(days), style: XText.meta.copyWith(color: XColors.textDim)),
                  ]),
                ),
              ]),
            ),
            const SizedBox(height: 20),
            SizedBox(
              height: 50,
              child: FilledButton(
                key: const Key('record-send'),
                style: XButtons.primary(),
                onPressed: () => m.decideRecording(r.call, send: true),
                child: Text(l.recordSend),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 50,
              child: TextButton(
                key: const Key('record-dont-send'),
                style: XButtons.destructive(),
                onPressed: () => m.decideRecording(r.call, send: false),
                child: Text(l.recordDontSend),
              ),
            ),
          ]),
        ),
      ),
    );
    return Material(
      color: Colors.black54,
      // A tap outside puts the choice aside (the chat's recording keeps a Decide); the 7 days still run
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => m.putRecordChoiceAside(r.call),
        child: Align(
          alignment: phone ? Alignment.bottomCenter : Alignment.center,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            // Taps on the card are the card's own
            child: GestureDetector(onTap: () {}, child: card),
          ),
        ),
      ),
    );
  }
}

/// The made video's first frame, small (16:9, the composition's shape) with a Play mark; a tap plays it in the system's
/// player over the app (MediaShow, the same player as a contact's video). A voice-only recording shows the mark alone.
class RecordingPoster extends StatefulWidget {
  const RecordingPoster(this.path, {super.key, required this.video});
  final String path;
  final bool video;

  @override
  State<RecordingPoster> createState() => _RecordingPosterState();
}

class _RecordingPosterState extends State<RecordingPoster> {
  Uint8List? _frame;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(RecordingPoster old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) _load();
  }

  Future<void> _load() async {
    final show = MediaShow.instance;
    if (show == null || !widget.video) return;
    try {
      final r = await show.video(widget.path, maxPixels: 320);
      if (mounted) setState(() => _frame = r.bytes);
    } on Object catch (_) {
      // No poster: the Play mark alone still plays it
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final frame = _frame;
    return Semantics(
      button: true,
      label: l.recordPlay,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: () => MediaShow.instance?.play(widget.path, title: l.recordTitle),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(XRadius.m),
          child: Container(
            width: 96,
            height: 56,
            color: Colors.black,
            child: Stack(fit: StackFit.expand, children: [
              if (frame != null) Image.memory(frame, fit: BoxFit.cover, gaplessPlayback: true),
              Center(
                child: Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.5), shape: BoxShape.circle),
                  child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 20),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The recordings of a chat's contact, newest first, above the messages.
class RecordingsStrip extends StatelessWidget {
  const RecordingsStrip(this.linkId, {super.key});
  final String linkId;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final list = m.recordingsWith(linkId);
    if (list.isEmpty) return const SizedBox.shrink();
    return Column(mainAxisSize: MainAxisSize.min, children: [
      for (final r in list.take(3)) RecordingTile(r, key: Key('recording-${r.call}')),
      const Divider(height: 1),
    ]);
  }
}

/// One recording in the chat, one short row like a file in a chat: its first frame (or a mark), the title and where it
/// stands, then the one thing to do now at the end (Decide, Make the video, or Share), the rest under ⋯ (Export
/// tracks, Delete from this device).
class RecordingTile extends StatelessWidget {
  const RecordingTile(this.r, {super.key});
  final RecordingInfo r;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final (line, actions) = _state(context, m, l);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      child: Row(
        children: [
          // Once the one video is made, its first frame stands for the recording and plays it in the app
          if (m.composed[r.call] case final made? when MediaShow.instance != null)
            RecordingPoster(made, video: r.video, key: Key('recording-play-${r.call}'))
          else
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(color: XColors.bg2, shape: BoxShape.circle),
              child: Icon(r.video ? Icons.videocam_rounded : Icons.mic_rounded, size: 20, color: XColors.text),
            ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l.recordTitle,
                  style: XText.body.copyWith(fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  line,
                  key: const Key('recording-state'),
                  style: XText.meta.copyWith(
                    color: XColors.textDim,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          ...actions,
        ],
      ),
    );
  }

  (String, List<Widget>) _state(BuildContext context, AppModel m, AppLocalizations l) {
    final len = recordClock(ownRecordingSize(r).$1);
    Widget text(String key, String label, VoidCallback? f) => TextButton(
      key: Key(key),
      onPressed: f,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        visualDensity: VisualDensity.compact,
      ),
      child: Text(label),
    );
    Widget icon(String key, IconData i, String tip, VoidCallback f) => IconButton(
      key: Key(key),
      tooltip: tip,
      onPressed: f,
      icon: Icon(i, size: 22, color: XColors.textDim),
    );
    void delete() => m.deleteRecording(r.call);
    switch (r.phase) {
      case RecordPhase.stopped when r.mine == null:
        return (len, [text('recording-choose', l.recordChoose, () => m.bringRecordChoiceBack(r.call))]);
      case RecordPhase.stopped:
        return (l.recordWaitingThem(r.contact), const []);
      case RecordPhase.sending when !r.complete:
        return (l.recordExchanging, const []);
      case RecordPhase.sending:
        final busy = m.composing.contains(r.call);
        final video = m.composed[r.call];
        final failed = m.composeFailed.contains(r.call);
        return (
          busy ? l.recordMakingVideo : (failed ? l.recordVideoFailed : len),
          [
            if (m.callRecorder != null && video == null)
              text('recording-make', l.recordMakeVideo, busy ? null : () => m.makeRecordingVideo(r.call)),
            if (video != null)
              icon('recording-share', Icons.ios_share_rounded, l.recordShareVideo, () => m.shareRecordingVideo(r.call)),
            _RecordingMore([
              if (m.callRecorder != null)
                (
                  'recording-tracks',
                  Icons.layers_outlined,
                  l.recordExportTracks,
                  () => m.exportRecordingTracks(r.call),
                ),
              ('recording-delete', Icons.delete_outline_rounded, l.recordDelete, delete),
            ]),
          ],
        );
      case RecordPhase.discarded:
        return (
          r.reason == 'expired' ? l.recordExpired : l.recordDiscarded,
          [icon('recording-delete', Icons.close_rounded, l.recordDelete, delete)],
        );
      default:
        return (len, const []);
    }
  }
}

/// The ⋯ of a recording: what is done less often, each with its mark.
class _RecordingMore extends StatelessWidget {
  const _RecordingMore(this.items);
  final List<(String, IconData, String, VoidCallback)> items;

  @override
  Widget build(BuildContext context) => PopupMenuButton<VoidCallback>(
    key: const Key('recording-more'),
    tooltip: context.l.filesMore,
    position: PopupMenuPosition.under,
    color: XColors.bg1,
    surfaceTintColor: Colors.transparent,
    elevation: 0,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(XRadius.l),
      side: BorderSide(color: XColors.lineStrong),
    ),
    icon: Icon(Icons.more_horiz_rounded, size: 22, color: XColors.textDim),
    itemBuilder: (_) => [
      for (final (key, icon, label, run) in items)
        PopupMenuItem(
          key: Key(key),
          value: run,
          child: Row(
            children: [
              Icon(icon, size: 18, color: XColors.textDim),
              const SizedBox(width: 16),
              Text(label, style: XText.body),
            ],
          ),
        ),
    ],
    onSelected: (f) => f(),
  );
}
