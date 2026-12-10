// SPDX-License-Identifier: AGPL-3.0-only
// Recording a voice message or a video message (D-213) from the phone's input bar (D-165 as built), as in
// Telegram, WhatsApp and Signal: the button sits where Send is while the field is empty. Hold it to record (a red dot,
// the time and the live waveform; for a video message the round live picture above the bar with a ring that fills over
// the minute), release to send, slide left to cancel, slide up to lock: then the finger can let go, and the bar offers
// delete, Stop (to listen or look first) and Send. A tap alone switches the button between the microphone and the
// camera where the phone records video messages (the choice is kept, as Telegram does), and says so above the field;
// elsewhere it says "Hold to record". The microphone, and the camera for a video message, are asked for on first use,
// after a plain sentence of why; after a no, the same sheet leads to Settings. One gesture code for both kinds.
// With the experimental "Voice message text" on (D-223), the words the phone hears form above the bar while a voice
// message is recorded ([VoiceWordsStrip]); locked, Text turns the take into the message field's text; a long press on
// Send offers "Send without text"; a chip on the strip switches the language the words are heard in.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/video_notes.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../state/camera_media.dart' show durationLabel;
import '../../state/circles.dart';
import '../../state/media.dart' show videoNoteMaxMs;
import '../../state/voice.dart';
import '../../theme/x_theme.dart';
import '../widgets/x_buttons.dart';
import 'circle_bubble.dart';
import 'voice_bubble.dart';

/// How far left a held finger cancels, and how far up it locks (logical pixels).
const voiceCancelSlide = 110.0;
const voiceLockSlide = 80.0;

/// A tap of the phone's haptics; nothing where there are none.
void _haptic(Future<void> Function() tap) => unawaited(tap().catchError((Object _) {}));

/// How long a finger must stay on the button before a recording starts where a tap switches between voice and video
/// (and on a camera-only button): a shorter press is a tap, and neither the camera nor the microphone opens for it.
const videoHoldDelay = Duration(milliseconds: 250);

/// The input bar's button: press and hold to record what it shows (the microphone, or the camera for a video message);
/// a tap switches between them. The finished take goes to [rec]'s senders.
class VoiceMicButton extends StatefulWidget {
  const VoiceMicButton({super.key, required this.rec, required this.slide, required this.onHint, this.color});
  final ComposerRecorder rec;

  /// The button's colour at rest; the theme's dim text when `null` (the send review, always dark, makes it white).
  final Color? color;

  /// A tap alone: the input bar says what the button does now above the field, never over the button (the owner,
  /// 2026-12-01).
  final VoidCallback onHint;

  /// How far left the finger is (≤ 0), for the strip's "Slide to cancel".
  final ValueNotifier<double> slide;

  @override
  State<VoiceMicButton> createState() => _VoiceMicButtonState();
}

class _VoiceMicButtonState extends State<VoiceMicButton> {
  Offset? _down;
  bool _pressed = false;

  ComposerRecorder get rec => widget.rec;

  Future<void> _begin() async {
    final video = rec.isVideo;
    MicPermission perm;
    try {
      perm = await (video ? rec.video!.notes.permission() : rec.voice!.notes.permission());
    } on Object {
      perm = MicPermission.undetermined;
    }
    if (!mounted) return;
    if (perm != MicPermission.granted) {
      _pressed = false;
      await (video ? askCamera(context, rec.video!.notes) : askMicrophone(context, rec.voice!.notes));
      return;
    }
    // Where a tap switches the kind, a recorder starts only for a hold: never the camera or the microphone for a tap
    if ((video || rec.canSwitch) && _pressed) await Future<void>.delayed(videoHoldDelay);
    if (!mounted) return;
    if (!_pressed) {
      _tap();
      return;
    }
    _haptic(HapticFeedback.mediumImpact);
    final ok = await rec.active.start();
    if (!mounted) return;
    if (!ok) {
      final l = context.l;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(video ? l.circleNotStarted : l.voiceNotStarted)));
      return;
    }
    // Let go while the recorder was starting: as a release
    if (!_pressed && rec.phase == VoicePhase.holding) await _send();
  }

  Future<void> _send() async {
    if (!await rec.send()) _tap();
  }

  /// A tap alone: the other kind, where there are two; then the hint says what a hold does now.
  void _tap() {
    if (!mounted) return;
    rec.toggleMode();
    widget.onHint();
  }

  void _move(PointerMoveEvent e) {
    final d = _down;
    if (d == null || rec.phase != VoicePhase.holding) return;
    final delta = e.position - d;
    widget.slide.value = math.min(0, delta.dx);
    if (delta.dx < -voiceCancelSlide) {
      _pressed = false;
      widget.slide.value = 0;
      _haptic(HapticFeedback.lightImpact);
      unawaited(rec.active.cancel());
    } else if (delta.dy < -voiceLockSlide) {
      widget.slide.value = 0;
      _haptic(HapticFeedback.selectionClick);
      rec.active.lock();
    }
  }

  void _up() {
    _pressed = false;
    _down = null;
    widget.slide.value = 0;
    if (rec.phase == VoicePhase.holding) unawaited(_send());
  }

  @override
  Widget build(BuildContext context) {
    final holding = rec.phase == VoicePhase.holding;
    final video = rec.isVideo;
    final l = context.l;
    return Semantics(
      button: true,
      label: video ? l.composerVideoNote : l.composerVoice,
      hint: holdHintOf(l, rec),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (rec.phase != VoicePhase.idle) return;
          _pressed = true;
          _down = e.position;
          unawaited(_begin());
        },
        onPointerMove: _move,
        onPointerUp: (_) => _up(),
        onPointerCancel: (_) {
          _pressed = false;
          _down = null;
          widget.slide.value = 0;
          if (rec.phase == VoicePhase.holding) unawaited(rec.active.cancel());
        },
        child: AnimatedContainer(
          key: Key(video ? 'composer-mic-video' : 'composer-mic-voice'),
          duration: XMotion.fast,
          width: holding ? 56 : 48,
          height: holding ? 56 : 48,
          decoration: BoxDecoration(shape: BoxShape.circle, color: holding ? XColors.accentFill : Colors.transparent),
          child: Icon(
              video
                  ? (holding ? Icons.videocam_rounded : Icons.videocam_outlined)
                  : (holding ? Icons.mic_rounded : Icons.mic_none_rounded),
              size: holding ? 28 : 24,
              color: holding ? XColors.onAccent : (widget.color ?? XColors.textDim)),
        ),
      ),
    );
  }
}

/// What a hold on [rec]'s button records, said after a tap: which kind and that a tap switches, where there are two.
String holdHintOf(AppLocalizations l, ComposerRecorder? rec) {
  if (rec == null || !rec.canVideo) return l.voiceHoldToRecord;
  if (!rec.canSwitch) return l.circleHoldToRecord;
  return rec.isVideo ? l.circleHintVideo : l.circleHintVoice;
}

/// Send while recording is locked or stopped: the bar's right button.
class VoiceSendButton extends StatelessWidget {
  const VoiceSendButton({super.key, required this.onPressed, this.video = false, this.onSendWithoutText});
  final VoidCallback onPressed;
  /// A video message is recorded: the button says so (VoiceOver).
  final bool video;

  /// The take was heard with words (D-223): a long press offers "Send without text".
  final VoidCallback? onSendWithoutText;

  Future<void> _offer(BuildContext context) async {
    final l = context.l;
    final go = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: XColors.bg1,
      builder: (sheet) => SafeArea(
        child: ListTile(
          key: const Key('voice-send-without-text'),
          leading: Icon(Icons.subtitles_off_outlined, color: XColors.textDim),
          title: Text(l.voiceSendWithoutText),
          onTap: () => Navigator.pop(sheet, true),
        ),
      ),
    );
    if (go == true) onSendWithoutText?.call();
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(4),
        child: IconButton(
          // The button's own long press: its tooltip would take an outer one (D-223)
          onLongPress: onSendWithoutText == null ? null : () => unawaited(_offer(context)),
          key: const Key('voice-send'),
          tooltip: video ? context.l.circleSend : context.l.voiceSend,
          onPressed: onPressed,
          style: XButtons.primary().copyWith(
            shape: const WidgetStatePropertyAll(CircleBorder()),
            minimumSize: const WidgetStatePropertyAll(Size(40, 40)),
            padding: const WidgetStatePropertyAll(EdgeInsets.zero),
          ),
          icon: Icon(Icons.arrow_upward_rounded, size: 20, color: XColors.onAccent),
        ),
      );
}

/// Above the bar while a voice message is recorded with "Voice message text" on (D-223, LIVE-TRANSCRIPT §4): the
/// words as the phone hears them, settled ones in the text colour, the newest unsettled ones dimmed and italic; up to
/// two lines while held (the newest in view), four once locked, and the settled words read-only once stopped. Nothing
/// until the first word: no "Listening…". Beside the words, the language chip (`RU`, `EN`): a tap lists the languages
/// the phone can hear and a pick hears the take again in that one ([VoiceRecording.pickLanguage]). Under them, when
/// the language's model is not on the phone, one plain line and one button that fetches it, then its progress, or
/// what to do when it failed; nothing is fetched without that tap.
class VoiceWordsStrip extends StatelessWidget {
  const VoiceWordsStrip({super.key, required this.rec});
  final VoiceRecording rec;

  @override
  Widget build(BuildContext context) {
    final review = rec.phase == VoicePhase.review;
    final settledText = review ? (rec.take?.transcript?.text ?? rec.settledText) : rec.settledText;
    final volatile = review ? null : rec.volatile;
    final lang = rec.language;
    final words = settledText.isNotEmpty || volatile != null;
    final status = lang != null &&
        (lang.model != VoiceModel.ready ||
            rec.downloadProgress != null ||
            rec.downloadFailed != null ||
            rec.rehearing);
    // Once stopped or once picked, the chip stays (another language may hear what this one did not)
    final chipAlone = lang != null && (review || rec.languageChanged);
    if (!rec.listening || !(words || status || chipAlone)) return const SizedBox.shrink();
    final lines = rec.phase == VoicePhase.holding ? 2 : 4;
    final base = XText.body.copyWith(color: XColors.text);
    final spans = <InlineSpan>[
      for (final w in review ? const <VoiceWords>[] : rec.settled)
        TextSpan(
          text: '${w.text.trim()} ',
          style: w.confidence < voiceTextMinConfidence ? base.copyWith(color: XColors.textDim) : base,
        ),
      if (review) TextSpan(text: settledText, style: base),
      if (volatile != null)
        TextSpan(
          text: volatile.text.trim(),
          style: base.copyWith(color: XColors.textDim, fontStyle: FontStyle.italic),
        ),
    ];
    final text = words
        // Read once per settled phrase, not per heard word (VoiceOver)
        ? Semantics(
            liveRegion: true,
            label: settledText,
            child: ExcludeSemantics(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: (base.fontSize ?? 15) * (base.height ?? 1.35) * lines + 2),
                child: SingleChildScrollView(
                  reverse: true,
                  child: Text.rich(TextSpan(children: spans), key: const Key('voice-words-text')),
                ),
              ),
            ),
          )
        : const SizedBox.shrink();
    return Container(
      key: const Key('voice-words'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: XSpace.m, vertical: XSpace.s),
      decoration: BoxDecoration(
        color: XColors.bg2,
        borderRadius: BorderRadius.circular(XRadius.l),
        border: Border.all(color: XColors.line),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: text),
          if (lang != null) ...[
            const SizedBox(width: 8),
            VoiceLanguageChip(rec: rec, language: lang),
          ],
        ]),
        if (status) Padding(padding: const EdgeInsets.only(top: 8), child: _VoiceLanguageLine(rec: rec, language: lang)),
      ]),
    );
  }
}

/// The language the words are heard in, as a small chip (`RU`); a tap lists the languages the phone can hear.
class VoiceLanguageChip extends StatelessWidget {
  const VoiceLanguageChip({super.key, required this.rec, required this.language});
  final VoiceRecording rec;
  final VoiceLanguage language;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: context.l.voiceLangChipLabel(language.name.isNotEmpty ? language.name : language.shortName),
        child: ExcludeSemantics(
          child: InkWell(
            key: const Key('voice-lang-chip'),
            borderRadius: BorderRadius.circular(XRadius.l),
            onTap: () => unawaited(pickVoiceLanguage(context, rec)),
            child: Container(
              constraints: const BoxConstraints(minWidth: 40, minHeight: 28),
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(XRadius.l),
                border: Border.all(color: XColors.accentLine),
              ),
              child: Text(language.mark,
                  key: const Key('voice-lang-mark'), style: XText.label.copyWith(color: XColors.accent)),
            ),
          ),
        ),
      );
}

/// The language list of the chip: the languages the phone hears now first, then those it can fetch, then those only
/// Settings can add; a pick hears the take again in it.
Future<void> pickVoiceLanguage(BuildContext context, VoiceRecording rec) async {
  final ui = Localizations.maybeLocaleOf(context)?.toLanguageTag();
  final list = await rec.languages(ui: ui);
  if (list.isEmpty || !context.mounted) return;
  int rank(VoiceModel m) => switch (m) {
        VoiceModel.ready => 0,
        VoiceModel.download => 1,
        VoiceModel.settings => 2,
        VoiceModel.unsupported => 3,
      };
  String label(VoiceLanguage l) {
    final n = l.name.isNotEmpty ? l.name : l.tag;
    return n.isEmpty ? n : n[0].toUpperCase() + n.substring(1);
  }

  final sorted = [
    for (final l in list)
      if (l.model != VoiceModel.unsupported) l,
  ]..sort((a, b) {
      final r = rank(a.model).compareTo(rank(b.model));
      return r != 0 ? r : label(a).toLowerCase().compareTo(label(b).toLowerCase());
    });
  final current = rec.language?.tag;
  final l = context.l;
  final picked = await showModalBottomSheet<String>(
    context: context,
    backgroundColor: XColors.bg1,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.7),
        child: Column(key: const Key('voice-lang-sheet'), mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
            child: Text(l.voiceLangTitle, style: XText.title),
          ),
          Flexible(
            child: ListView(shrinkWrap: true, children: [
              for (final lang in sorted)
                ListTile(
                  key: Key('voice-lang-${lang.tag}'),
                  title: Text(label(lang)),
                  subtitle: switch (lang.model) {
                    VoiceModel.download => Text(l.voiceLangNotOnPhone),
                    VoiceModel.settings => Text(l.voiceLangInSettings),
                    _ => null,
                  },
                  trailing: lang.tag == current ? Icon(Icons.check_rounded, color: XColors.accent) : null,
                  onTap: () => Navigator.pop(sheet, lang.tag),
                ),
            ]),
          ),
        ]),
      ),
    ),
  );
  if (picked == null || picked == current) return;
  await rec.pickLanguage(picked, ui: ui);
}

/// Under the words when the language's model is not on the phone, or while the take is heard again: what is going on
/// in one plain line, and the one button that fetches the model.
class _VoiceLanguageLine extends StatelessWidget {
  const _VoiceLanguageLine({required this.rec, required this.language});
  final VoiceRecording rec;
  final VoiceLanguage language;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final name = language.shortName;
    final dim = XText.bodyDim;
    final progress = rec.downloadProgress;
    final failed = rec.downloadFailed;
    if (rec.rehearing) {
      return Row(key: const Key('voice-lang-hearing'), children: [
        const SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 2)),
        const SizedBox(width: 8),
        Expanded(child: Text(l.voiceLangHearing(name), style: dim)),
      ]);
    }
    if (progress != null) {
      return Column(key: const Key('voice-lang-progress'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(l.voiceLangGetting(name, (progress * 100).floor().clamp(0, 100)), style: dim),
        const SizedBox(height: 4),
        LinearProgressIndicator(value: progress, minHeight: 4, color: XColors.accentFill, backgroundColor: XColors.line),
      ]);
    }
    if (failed != null && failed != VoiceDownloadFailure.settings) {
      return Column(key: const Key('voice-lang-failed'), crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(switch (failed) {
          VoiceDownloadFailure.network => l.voiceLangFailedNetwork(name),
          VoiceDownloadFailure.space => l.voiceLangFailedSpace(name),
          _ => l.voiceLangFailed(name),
        }, style: dim),
        TextButton(
          key: const Key('voice-lang-retry'),
          style: XButtons.tertiary(),
          onPressed: () => unawaited(rec.getLanguage()),
          child: Text(l.voiceLangRetry),
        ),
      ]);
    }
    return switch (failed == VoiceDownloadFailure.settings ? VoiceModel.settings : language.model) {
      VoiceModel.download => Column(
          key: const Key('voice-lang-missing'), crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(l.voiceLangMissing(name), style: dim),
          TextButton.icon(
            key: const Key('voice-lang-get'),
            style: XButtons.tertiary(),
            onPressed: () => unawaited(rec.getLanguage()),
            icon: const Icon(Icons.download_rounded, size: 20),
            label: Text(l.voiceLangGet(name)),
          ),
        ]),
      VoiceModel.settings => Text(l.voiceLangSettings(name), key: const Key('voice-lang-settings'), style: dim),
      VoiceModel.unsupported => Text(l.voiceLangUnsupported(name), key: const Key('voice-lang-unsupported'), style: dim),
      VoiceModel.ready => const SizedBox.shrink(),
    };
  }
}

/// Above the input field after a tap alone on the microphone, as WhatsApp's: "Hold to record, release to send", for
/// about two seconds; it takes its own line above the bar, so the microphone stays where it was and tappable.
class VoiceHoldHint extends StatelessWidget {
  const VoiceHoldHint({super.key, this.rec});

  /// The button it speaks of: where it records video messages too, the hint says which kind a hold records now and
  /// that a tap switches.
  final ComposerRecorder? rec;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.centerRight,
        child: Container(
          key: const Key('voice-hold-hint'),
          margin: const EdgeInsets.only(bottom: 8, right: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: XColors.inverseSurface,
            borderRadius: BorderRadius.circular(XRadius.l),
          ),
          child: Text(holdHintOf(context.l, rec), style: XText.meta.copyWith(color: XColors.inverseText)),
        ),
      );
}

/// Above the bar while a finger holds the microphone: slide up to lock.
class VoiceLockHint extends StatelessWidget {
  const VoiceLockHint({super.key});

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.centerRight,
        child: Tooltip(
          message: context.l.voiceLockHint,
          child: Container(
            key: const Key('voice-lock-hint'),
            margin: const EdgeInsets.only(bottom: 8, right: 8),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            decoration: BoxDecoration(
              color: XColors.bg2,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: XColors.line),
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.lock_outline_rounded, size: 20, color: XColors.textDim),
              Icon(Icons.keyboard_arrow_up_rounded, size: 20, color: XColors.textMute),
            ]),
          ),
        ),
      );
}

/// The bar's content while there is a recording: what [rec]'s phase offers.
class VoiceStrip extends StatelessWidget {
  const VoiceStrip({super.key, required this.rec, required this.slide, this.onText});
  final VoiceRecording rec;
  final ValueNotifier<double> slide;

  /// "Text" while locked, where the take is heard (D-223): its words go to the message field and the audio is deleted.
  final VoidCallback? onText;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final time = Text(durationLabel(rec.elapsedMs),
        key: const Key('voice-elapsed'), style: XText.body.copyWith(fontFeatures: const [FontFeature.tabularFigures()]));
    final dot = Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(shape: BoxShape.circle, color: XColors.danger),
    );
    final delete = IconButton(
      key: const Key('voice-delete'),
      tooltip: l.voiceDelete,
      onPressed: () => unawaited(rec.cancel()),
      icon: Icon(Icons.delete_outline_rounded, size: 24, color: XColors.danger),
    );
    return switch (rec.phase) {
      VoicePhase.holding => Padding(
          key: const Key('voice-strip-holding'),
          padding: const EdgeInsets.only(left: 16),
          child: Row(children: [
            dot,
            const SizedBox(width: 8),
            time,
            const SizedBox(width: 12),
            Expanded(child: _Live(rec)),
            const SizedBox(width: 8),
            ValueListenableBuilder<double>(
              valueListenable: slide,
              builder: (context, dx, child) => Transform.translate(
                offset: Offset(dx * 0.6, 0),
                child: Opacity(opacity: (1 + dx / voiceCancelSlide).clamp(0.2, 1), child: child),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.chevron_left_rounded, size: 20, color: XColors.textMute),
                Text(l.voiceSlideToCancel,
                    key: const Key('voice-slide-cancel'), style: XText.meta.copyWith(color: XColors.textMute)),
              ]),
            ),
          ]),
        ),
      VoicePhase.locked => Row(key: const Key('voice-strip-locked'), children: [
          delete,
          dot,
          const SizedBox(width: 8),
          time,
          const SizedBox(width: 12),
          Expanded(child: _Live(rec)),
          if (onText != null && rec.listening)
            IconButton(
              key: const Key('voice-to-text'),
              tooltip: l.voiceToText,
              onPressed: onText,
              icon: Icon(Icons.short_text_rounded, size: 26, color: XColors.accent),
            ),
          IconButton(
            key: const Key('voice-stop'),
            tooltip: l.voiceStop,
            onPressed: () => unawaited(rec.stopForReview()),
            icon: Icon(Icons.stop_circle_outlined, size: 28, color: XColors.danger),
          ),
        ]),
      VoicePhase.review => _Review(rec, delete: delete),
      VoicePhase.idle => const SizedBox.shrink(),
    };
  }
}

/// The bar's content while there is a recording of either kind.
class RecordStrip extends StatelessWidget {
  const RecordStrip({super.key, required this.rec, required this.slide, this.onText});
  final ComposerRecorder rec;
  final ValueNotifier<double> slide;

  /// A voice message's "Text" (D-223), where the chat offers it.
  final VoidCallback? onText;

  @override
  Widget build(BuildContext context) => rec.isVideo
      ? CircleStrip(rec: rec.video!, slide: slide)
      : VoiceStrip(rec: rec.voice!, slide: slide, onText: onText);
}

/// The bar while a video message is recorded: the red dot and the time, then "Slide to cancel" (holding), Stop
/// (locked), or the take's length with Play (stopped); delete once the finger is off.
class CircleStrip extends StatelessWidget {
  const CircleStrip({super.key, required this.rec, required this.slide});
  final VideoNoteRecording rec;
  final ValueNotifier<double> slide;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final time = Text(durationLabel(rec.elapsedMs),
        key: const Key('circle-elapsed'), style: XText.body.copyWith(fontFeatures: const [FontFeature.tabularFigures()]));
    final dot = Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(shape: BoxShape.circle, color: XColors.danger),
    );
    final delete = IconButton(
      key: const Key('circle-delete'),
      tooltip: l.voiceDelete,
      onPressed: () => unawaited(rec.cancel()),
      icon: Icon(Icons.delete_outline_rounded, size: 24, color: XColors.danger),
    );
    return switch (rec.phase) {
      VoicePhase.holding => Padding(
          key: const Key('circle-strip-holding'),
          padding: const EdgeInsets.only(left: 16),
          child: Row(children: [
            dot,
            const SizedBox(width: 8),
            time,
            const Spacer(),
            ValueListenableBuilder<double>(
              valueListenable: slide,
              builder: (context, dx, child) => Transform.translate(
                offset: Offset(dx * 0.6, 0),
                child: Opacity(opacity: (1 + dx / voiceCancelSlide).clamp(0.2, 1), child: child),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.chevron_left_rounded, size: 20, color: XColors.textMute),
                Text(l.voiceSlideToCancel, style: XText.meta.copyWith(color: XColors.textMute)),
              ]),
            ),
            const SizedBox(width: 8),
          ]),
        ),
      VoicePhase.locked => Row(key: const Key('circle-strip-locked'), children: [
          delete,
          dot,
          const SizedBox(width: 8),
          time,
          const Spacer(),
          IconButton(
            key: const Key('circle-stop'),
            tooltip: l.voiceStop,
            onPressed: () => unawaited(rec.stopForReview()),
            icon: Icon(Icons.stop_circle_outlined, size: 28, color: XColors.danger),
          ),
        ]),
      VoicePhase.review => Row(key: const Key('circle-strip-review'), children: [
          delete,
          const Spacer(),
          Text(durationLabel(rec.takeMs ?? 0), style: XText.meta.copyWith(color: XColors.textDim)),
          const SizedBox(width: 8),
        ]),
      VoicePhase.idle => const SizedBox.shrink(),
    };
  }
}

/// The side of the round preview above the bar: about 240 points, smaller on a narrow screen.
double circlePreviewSide(BuildContext context) => math.min(240, MediaQuery.sizeOf(context).width * 0.62);

/// Above the bar while a video message is recorded: the camera's live picture in a circle (mirrored for the front
/// camera, as a mirror is; the file never is), a ring that fills over the minute, and the button that flips the
/// camera without stopping. Stopped: the take itself in the circle, playing with sound; a tap pauses or plays it.
class CircleRecordPreview extends StatelessWidget {
  const CircleRecordPreview({super.key, required this.rec});
  final VideoNoteRecording rec;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final side = circlePreviewSide(context);
    final review = rec.phase == VoicePhase.review;
    final texture = rec.texture;
    final hub = CircleHub.instance;
    final path = rec.path;
    final Widget picture;
    if (review) {
      // The take's first frame under its player: shown before the player opens and after it plays to its end
      final first = path == null
          ? const SizedBox.shrink()
          : FutureBuilder<Uint8List?>(
              future: circleFirstFrame(path),
              builder: (context, s) => s.data == null
                  ? const SizedBox.shrink()
                  : Image.memory(s.data!,
                      key: const Key('circle-preview-first'),
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => const SizedBox.shrink()),
            );
      picture = ListenableBuilder(
        listenable: hub,
        builder: (context, _) {
          final player = hub.playerOf(videoNoteDraftId);
          return Semantics(
            button: true,
            label: hub.soundPlaying(videoNoteDraftId) ? l.voicePause : l.voicePlay,
            child: GestureDetector(
              key: const Key('circle-preview-play'),
              behavior: HitTestBehavior.opaque,
              onTap: path == null ? null : () => unawaited(hub.tap(videoNoteDraftId, path)),
              child: Stack(fit: StackFit.expand, children: [
                ColoredBox(color: Colors.black, child: first),
                if (player != null) player.view(),
                // Until the player has drawn (opened, back at its start after its end): its first frame, never black
                if (player != null && !hub.drawn(videoNoteDraftId))
                  KeyedSubtree(key: const Key('circle-preview-cover'), child: first),
                if (!hub.soundPlaying(videoNoteDraftId))
                  const Center(child: Icon(Icons.play_arrow_rounded, size: 56, color: Colors.white)),
                if (hub.sound == videoNoteDraftId)
                  CircleRing(
                    positionMs: player?.positionMs ?? 0,
                    durationMs: player?.durationMs ?? 0,
                    running: player?.playing ?? false,
                    color: XColors.onAccent,
                  ),
              ]),
            ),
          );
        },
      );
    } else {
      picture = Stack(fit: StackFit.expand, children: [
        const ColoredBox(color: Colors.black),
        if (texture != null)
          Transform.flip(flipX: rec.front, child: Texture(key: const Key('circle-live'), textureId: texture)),
        CircleRing(
          positionMs: rec.elapsedMs,
          durationMs: videoNoteMaxMs,
          running: rec.phase == VoicePhase.holding || rec.phase == VoicePhase.locked,
          color: XColors.danger,
        ),
      ]);
    }
    return Padding(
      key: const Key('circle-record-preview'),
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
        const SizedBox(width: 48),
        SizedBox.square(dimension: side, child: ClipOval(child: picture)),
        SizedBox(
          width: 48,
          child: review
              ? null
              : IconButton(
                  key: const Key('circle-flip'),
                  tooltip: l.circleFlip,
                  onPressed: () => unawaited(rec.flip()),
                  icon: Icon(Icons.cameraswitch_outlined, size: 24, color: XColors.textDim),
                ),
        ),
      ]),
    );
  }
}

/// The live loudness, newest on the right.
class _Live extends StatelessWidget {
  const _Live(this.rec);
  final VoiceRecording rec;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, c) {
        final n = math.max(1, (c.maxWidth / 5).floor());
        final last = rec.live.length > n ? rec.live.sublist(rec.live.length - n) : rec.live;
        return VoiceWaveform(
          key: const Key('voice-live'),
          waveform: [for (var i = last.length; i < n; i++) 0, for (final v in last) (v * 255).round().clamp(0, 255)],
          progress: 1,
          played: XColors.accent,
          rest: XColors.textMute,
          width: c.maxWidth,
          height: 24,
        );
      });
}

/// A stopped take: listen, delete or send.
class _Review extends StatelessWidget {
  const _Review(this.rec, {required this.delete});
  final VoiceRecording rec;
  final Widget delete;

  static const _id = voiceDraftId;

  @override
  Widget build(BuildContext context) {
    final player = VoicePlayback.shared;
    final take = rec.take;
    final path = rec.path;
    final wave = waveformOf(take?.levels ?? const []);
    return Row(key: const Key('voice-strip-review'), children: [
      delete,
      if (player != null && path != null)
        ListenableBuilder(
          listenable: player,
          builder: (context, _) => IconButton(
            key: const Key('voice-preview'),
            tooltip: player.isPlaying(_id) ? context.l.voicePause : context.l.voicePlay,
            onPressed: () => unawaited(player.toggle(_id, path, durationHintMs: take?.durationMs ?? 0)),
            icon: Icon(player.isPlaying(_id) ? Icons.pause_rounded : Icons.play_arrow_rounded,
                size: 26, color: XColors.accent),
          ),
        ),
      Expanded(
        child: LayoutBuilder(
          builder: (context, c) => player == null
              ? const SizedBox.shrink()
              : ListenableBuilder(
                  listenable: player,
                  builder: (context, _) => VoiceWaveform(
                    waveform: wave,
                    progress: player.progressOf(_id),
                    played: XColors.accent,
                    rest: XColors.textMute,
                    width: c.maxWidth,
                    height: 24,
                  ),
                ),
        ),
      ),
      const SizedBox(width: 8),
      Text(durationLabel(take?.durationMs ?? 0), style: XText.meta.copyWith(color: XColors.textDim)),
      const SizedBox(width: 4),
    ]);
  }
}

/// The microphone is not allowed yet: say why in one sentence, then the system's question; after a no, Settings.
Future<void> askMicrophone(BuildContext context, VoiceNotes notes) async {
  MicPermission p;
  try {
    p = await notes.permission();
  } on Object {
    p = MicPermission.undetermined;
  }
  if (p == MicPermission.granted || !context.mounted) return;
  final denied = p == MicPermission.denied;
  final l = context.l;
  final go = await showModalBottomSheet<bool>(
    context: context,
    backgroundColor: XColors.bg1,
    builder: (sheet) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
        child: Column(key: const Key('voice-mic-sheet'), mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.mic_rounded, size: 40, color: XColors.accent),
          const SizedBox(height: 12),
          Text(l.voiceMicTitle, style: XText.h2, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          Text(denied ? l.voiceMicDeniedBody : l.voiceMicBody,
              style: XText.body.copyWith(color: XColors.textDim), textAlign: TextAlign.center),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('voice-mic-go'),
              style: XButtons.primary(),
              onPressed: () => Navigator.pop(sheet, true),
              child: Text(denied ? l.voiceMicSettings : l.voiceMicContinue),
            ),
          ),
          TextButton(onPressed: () => Navigator.pop(sheet, false), child: Text(l.commonCancel)),
        ]),
      ),
    ),
  );
  if (go != true) return;
  try {
    if (denied) {
      await notes.openSettings();
    } else {
      await notes.requestPermission();
    }
  } on Object catch (e) {
    debugPrint('voice: permission: $e');
  }
}

/// The camera and the microphone are not both allowed yet (a video message needs both): say why in one sentence, then
/// the system's questions; after a no, Settings.
Future<void> askCamera(BuildContext context, VideoNotes notes) async {
  MicPermission p;
  try {
    p = await notes.permission();
  } on Object {
    p = MicPermission.undetermined;
  }
  if (p == MicPermission.granted || !context.mounted) return;
  final denied = p == MicPermission.denied;
  final l = context.l;
  final go = await showModalBottomSheet<bool>(
    context: context,
    backgroundColor: XColors.bg1,
    builder: (sheet) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
        child: Column(key: const Key('circle-camera-sheet'), mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.videocam_rounded, size: 40, color: XColors.accent),
          const SizedBox(height: 12),
          Text(l.circleCameraTitle, style: XText.h2, textAlign: TextAlign.center),
          const SizedBox(height: 8),
          Text(denied ? l.circleCameraDeniedBody : l.circleCameraBody,
              style: XText.body.copyWith(color: XColors.textDim), textAlign: TextAlign.center),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('circle-camera-go'),
              style: XButtons.primary(),
              onPressed: () => Navigator.pop(sheet, true),
              child: Text(denied ? l.voiceMicSettings : l.voiceMicContinue),
            ),
          ),
          TextButton(onPressed: () => Navigator.pop(sheet, false), child: Text(l.commonCancel)),
        ]),
      ),
    ),
  );
  if (go != true) return;
  try {
    if (denied) {
      await notes.openSettings();
    } else {
      await notes.requestPermission();
    }
  } on Object catch (e) {
    debugPrint('circle: permission: $e');
  }
}
