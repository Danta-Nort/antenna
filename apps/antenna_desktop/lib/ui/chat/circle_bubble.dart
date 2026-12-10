// SPDX-License-Identifier: AGPL-3.0-only
// A video message (D-213) in the conversation, as Telegram shows one: a round video of about 240 points
// without a bubble behind it, its length in a small pill. While it is on screen it plays by itself, muted, on a loop
// (only the circles on screen, a few players at most: the rest show their first frame); a tap plays it from the start
// with sound and a ring along its edge shows how far; a tap again pauses or resumes; a drag along the ring jumps there.
// The one playing with sound keeps playing in a small floating circle at the top right when it scrolls away
// ([CircleFloatHost]); a swipe to the right puts it away, leaving the chat stops it. One renderer for every chat type
// and both sides: a chat's file ([CircleBubble], one-to-one, Support, agents' chats, groups) and a note's
// ([CircleNoteBubble], Note to Self).
//
// What plays is only a file on this device: the owner's own recording, or the daemon's saved copy that passed the check,
// and only where the D-165 gate lets a received video be decoded (`cameraOriginalOf`); a circle the gate holds keeps
// the gate's own look (`fileLookOf`). Before the file is here: the first frame the contact described (the daemon's
// rebuilt poster, only where PROTOCOL §27.1 allows it; otherwise a quiet round tile) and a ring that turns. Reduced
// motion: nothing plays by itself. A contact's circle does not play by itself where the player reads it inside the app
// (the Mac, `CirclePlayers.decodesInApp`, D-213 as amended by D-226): its first frame from the OS's out-of-process
// thumbnail service and a play button until a tap; the owner's own circles still play by themselves. Where the
// device has no player (Linux, Windows) a circle is its first frame, and a tap opens the file with its app.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show DeviceGestureSettings;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;

import '../../host/circle_player.dart';
import '../../host/media_show.dart';
import '../../host/voice_notes.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/camera_media.dart' show durationLabel;
import '../../state/circles.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../files/file_actions.dart' show FileDecisionButtons;
import '../files/file_card.dart' show levelRuleLabel;
import '../files/file_menu.dart';
import '../files/image_thumbnail.dart' show cameraOriginalOf;

/// The side of a circle in the conversation: about 240 points, smaller on a narrow screen.
double circleSide(BuildContext context) => math.min(240, MediaQuery.sizeOf(context).width * 0.62);

/// The side of the floating circle.
const floatingCircleSide = 110.0;

/// The ring's width.
const _ring = 4.0;

/// First frames made by the OS's decoder from a file on this device, by file (asked once each).
final _frames = <String, Future<Uint8List?>>{};

/// The first frame of the circle at [path]; a [received] one from the OS's out-of-process thumbnail service where there
/// is one (D-226), never from the in-process decoder.
Future<Uint8List?> circleFirstFrame(String path, {bool received = false}) {
  final show = MediaShow.instance;
  final thumbs = received ? OsThumbnails.instance : null;
  if (show == null && thumbs == null) return Future.value();
  return _frames[path] ??= () async {
    try {
      if (thumbs != null) return (await thumbs.thumbnail(path, maxPixels: 480)).bytes;
      return (await show!.video(path, maxPixels: 480)).bytes;
    } on MediaShowException catch (e) {
      debugPrint('circle: no first frame: $e');
      return null;
    }
  }();
}

/// For tests: forget the first frames asked for.
@visibleForTesting
void clearCircleFramesForTest() => _frames.clear();

/// This side's own sent video message [f]: the file it was sent from while the app runs, then the copy kept in the
/// app's folder (by the offer's message ID, or the file's ID for a group's).
String? ownCirclePath(AppModel m, FileInfo f) {
  final local = m.localFileOf(f);
  if (local != null) return local;
  final folder = VoiceFolder.instance;
  if (folder == null) return null;
  for (final key in [f.messageId, f.id]) {
    if (key == null) continue;
    final p = folder.sentPath(key, ext: 'mp4');
    if (p != null) return p;
  }
  return null;
}

/// The length of this side's own sent video message [f], as its recording said.
int? _ownCircleMs(FileInfo f) {
  final folder = VoiceFolder.instance;
  if (folder == null) return null;
  for (final key in [f.messageId, f.id]) {
    if (key == null) continue;
    final info = folder.sentInfo(key);
    if (info != null) return info.$1;
  }
  return null;
}

/// Video message [f] of a chat (one-to-one, Support, agents' chats, groups), on either side.
class CircleBubble extends StatelessWidget {
  const CircleBubble(this.f, {super.key});
  final FileInfo f;

  /// The file [f] may play from now: the owner's own, or the received one the D-165 gate lets be decoded.
  static String? playablePath(AppModel m, FileInfo f) => f.incoming ? cameraOriginalOf(m, f) : ownCirclePath(m, f);

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final path = playablePath(m, f);
    final ms = f.media?.durationMs ?? (f.incoming ? null : _ownCircleMs(f)) ?? 0;
    final arriving = f.incoming && path == null && !f.awaitingDecision && f.state != 'accepted';
    final level = m.contactById(f.linkId)?.trust ?? 0;
    final circle = FileContextMenu(
      f,
      child: CircleView(
        id: f.id,
        path: path,
        durationMs: ms,
        poster: () =>
            path != null && MediaShow.instance != null ? circleFirstFrame(path, received: f.incoming) : m.posterOf(f),
        arriving: arriving,
        // A contact's bytes reach an in-app decoder only on a tap (D-226 item 3)
        autoplay: !(f.incoming && CirclePlayers.decodesInApp),
        onOpen: path == null ? null : () => unawaited(m.openLocalFile(path)),
      ),
    );
    if (!(f.incoming && f.awaitingDecision)) return circle;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      circle,
      const SizedBox(height: 8),
      Text(levelRuleLabel(l, level), style: XText.meta),
      const SizedBox(height: 8),
      FileDecisionButtons(f, level: level),
    ]);
  }
}

/// A video message in Note to Self: played from the note's own copy once it is on this device.
class CircleNoteBubble extends StatelessWidget {
  const CircleNoteBubble({super.key, required this.id, required this.file});
  final String id;
  final NoteFileInfo file;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final path = file.saved ? file.path : null;
    return CircleView(
      id: 'note-$id',
      path: path,
      // Its length as recorded, kept by the note's ID, or as the daemon's check read it (a note from another own
      // device, D-218), until its player knows it
      durationMs: VoiceFolder.instance?.sentInfo(id)?.$1 ?? file.durationMs ?? 0,
      poster: () => path == null ? Future.value() : circleFirstFrame(path),
      arriving: file.state == 'arriving',
      onOpen: path == null ? null : () => unawaited(m.openLocalFile(path)),
    );
  }
}

/// The circle itself, whatever its chat: [id] names its player, [path] is what it may play (`null`: nothing yet),
/// [poster] its first frame until a player shows one, [arriving] a ring that turns while the file comes, [autoplay]
/// whether it may play by itself, muted, while on screen (`false`: its first frame until a tap), [onOpen] what a tap
/// does where the device has no player.
class CircleView extends StatefulWidget {
  const CircleView(
      {super.key,
      required this.id,
      required this.path,
      required this.durationMs,
      required this.poster,
      this.arriving = false,
      this.autoplay = true,
      this.onOpen});

  final String id;
  final String? path;
  final int durationMs;
  final Future<Uint8List?> Function() poster;
  final bool arriving;
  final bool autoplay;
  final VoidCallback? onOpen;

  @override
  State<CircleView> createState() => _CircleViewState();
}

class _CircleViewState extends State<CircleView> {
  CircleHub get hub => CircleHub.instance;
  late Future<Uint8List?> _poster;
  String? _posterFor;
  ScrollPosition? _scroll;
  bool _visible = false;
  bool _checkQueued = false;

  @override
  void initState() {
    super.initState();
    hub.addListener(_onHub);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _askPoster();
    final pos = Scrollable.maybeOf(context)?.position;
    if (pos != _scroll) {
      _scroll?.removeListener(_queueCheck);
      _scroll = pos;
      _scroll?.addListener(_queueCheck);
    }
    _queueCheck();
  }

  @override
  void didUpdateWidget(covariant CircleView old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id) {
      hub.hidden(old.id);
      _visible = false;
    }
    if (old.path != widget.path || old.id != widget.id) _askPoster();
    _queueCheck();
  }

  void _askPoster() {
    final key = '${widget.id}:${widget.path}';
    if (_posterFor == key) return;
    _posterFor = key;
    _poster = widget.poster();
  }

  void _onHub() {
    if (mounted) setState(() {});
  }

  bool get _autoplay => widget.autoplay && !(MediaQuery.maybeDisableAnimationsOf(context) ?? false);

  /// After the frame: is at least half of the circle inside its scrolling list (or on screen, outside of one)?
  void _queueCheck() {
    if (_checkQueued) return;
    _checkQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkQueued = false;
      if (!mounted) return;
      final visible = _onScreen();
      if (visible) {
        hub.shown(widget.id, widget.path, autoplay: _autoplay);
      } else if (_visible) {
        hub.hidden(widget.id);
      }
      _visible = visible;
    });
  }

  bool _onScreen() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return false;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    final scrollable = Scrollable.maybeOf(context);
    final view = scrollable?.context.findRenderObject();
    final Rect port;
    if (view is RenderBox && view.hasSize) {
      port = view.localToGlobal(Offset.zero) & view.size;
    } else {
      port = Offset.zero & MediaQuery.sizeOf(context);
    }
    final cut = rect.intersect(port);
    if (cut.isEmpty || cut.width <= 0 || cut.height <= 0) return false;
    return cut.width * cut.height >= rect.width * rect.height / 2;
  }

  @override
  void dispose() {
    hub.removeListener(_onHub);
    _scroll?.removeListener(_queueCheck);
    if (_visible) hub.hidden(widget.id);
    super.dispose();
  }

  Future<void> _tap() async {
    final path = widget.path;
    if (path == null) return;
    // No player here, or not for this file (a contact's circle on Android): it opens as its chat says
    if (!CirclePlayers.plays(path)) {
      widget.onOpen?.call();
      return;
    }
    await hub.tap(widget.id, path);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final side = circleSide(context);
    final id = widget.id;
    final player = hub.playerOf(id);
    final withSound = hub.sound == id;
    final total = player != null && player.durationMs > 0 ? player.durationMs : widget.durationMs;
    final shown = withSound && player != null ? math.max(0, total - player.positionMs) : total;
    final tag = id.startsWith('note-') ? id : id.substring(0, math.min(8, id.length));
    Widget poster(String key) => FutureBuilder<Uint8List?>(
          future: _poster,
          builder: (context, s) => s.data == null
              ? ColoredBox(color: XColors.bg2)
              : Image.memory(s.data!,
                  key: Key(key),
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => ColoredBox(color: XColors.bg2)),
        );
    final picture = Stack(fit: StackFit.expand, children: [
      poster('circle-poster-$tag'),
      if (player != null) KeyedSubtree(key: Key('circle-video-$tag'), child: player.view()),
      // Until the player has drawn (opened, back at its start after its end, a tap's restart): its first frame, never black
      if (player != null && !hub.drawn(id)) poster('circle-cover-$tag'),
      if (widget.arriving)
        Center(
          child: SizedBox(
              key: Key('circle-arriving-$tag'),
              width: 40,
              height: 40,
              child: const CircularProgressIndicator(strokeWidth: 3, color: Colors.white)),
        )
      else if ((withSound && player != null && !player.playing) || (widget.path != null && player == null))
        Center(
          child: Container(
            width: 48,
            height: 48,
            decoration: const BoxDecoration(color: Color(0x73000000), shape: BoxShape.circle),
            child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 32),
          ),
        ),
      if (withSound)
        CircleRing(
          key: Key('circle-ring-$tag'),
          positionMs: player?.positionMs ?? 0,
          durationMs: player?.durationMs ?? 0,
          running: player?.playing ?? false,
        ),
    ]);
    // One node for a screen reader: "Video message, 0:12", a button that plays it (the pill and the ring say nothing more)
    return Semantics(
      button: widget.path != null,
      label: l.circleLabel(durationLabel(total)),
      onTap: widget.path == null ? null : () => unawaited(_tap()),
      excludeSemantics: true,
      child: SizedBox.square(
        key: Key('circle-$tag'),
        dimension: side,
        child: Stack(children: [
          Positioned.fill(
            child: GestureDetector(
              key: Key('circle-tap-$tag'),
              behavior: HitTestBehavior.opaque,
              onTap: widget.path == null ? null : () => unawaited(_tap()),
              child: ClipOval(child: picture),
            ),
          ),
          // The ring takes a drag while the circle plays with sound: the angle is the position (12 o'clock the start)
          if (withSound)
            Positioned.fill(
              child: ClipPath(
                clipper: const _RingClip(),
                // A short slop: a finger moving along the ring is the ring's, not the list's scroll
                child: MediaQuery(
                  data: MediaQuery.of(context).copyWith(gestureSettings: const DeviceGestureSettings(touchSlop: 4)),
                  child: GestureDetector(
                  key: Key('circle-ring-drag-$tag'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => unawaited(_tap()),
                  onPanStart: (d) => unawaited(hub.seek(id, ringFraction(d.localPosition, side))),
                  onPanUpdate: (d) => unawaited(hub.seek(id, ringFraction(d.localPosition, side))),
                  ),
                ),
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 8,
            child: Center(child: _LengthPill(durationLabel(shown), key: Key('circle-length-$tag'))),
          ),
        ]),
      ),
    );
  }
}

/// Where along a circle of [side] a point [p] is, 0…1, clockwise from 12 o'clock.
double ringFraction(Offset p, double side) {
  final c = Offset(side / 2, side / 2);
  final d = p - c;
  var a = math.atan2(d.dx, -d.dy);
  if (a < 0) a += 2 * math.pi;
  return (a / (2 * math.pi)).clamp(0.0, 1.0);
}

/// The outer band of the circle (about 36 points wide) that takes a drag; the middle stays the tap's.
class _RingClip extends CustomClipper<Path> {
  const _RingClip();

  @override
  Path getClip(Size size) {
    final r = size.shortestSide / 2;
    final c = size.center(Offset.zero);
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addOval(Rect.fromCircle(center: c, radius: r))
      ..addOval(Rect.fromCircle(center: c, radius: math.max(0, r - 36)));
  }

  @override
  bool shouldReclip(covariant _RingClip old) => false;
}

/// How far a circle has played, as a ring along its edge (from 12 o'clock, clockwise).
class CircleRingPainter extends CustomPainter {
  CircleRingPainter(this.progress, {this.color});
  final double progress;
  final Color? color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(_ring / 2 + 1);
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = _ring
      ..color = const Color(0x40FFFFFF);
    canvas.drawArc(rect, 0, 2 * math.pi, false, track);
    if (progress <= 0) return;
    final done = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = _ring
      ..strokeCap = StrokeCap.round
      ..color = color ?? Colors.white;
    canvas.drawArc(rect, -math.pi / 2, 2 * math.pi * progress.clamp(0.0, 1.0), false, done);
  }

  @override
  bool shouldRepaint(covariant CircleRingPainter old) => old.progress != progress || old.color != color;
}

/// White text on a dark rounded patch.
class _LengthPill extends StatelessWidget {
  const _LengthPill(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(color: const Color(0x8C000000), borderRadius: BorderRadius.circular(XRadius.m)),
        child: Text(text,
            style: XText.meta.copyWith(
                color: Colors.white, fontWeight: FontWeight.w600, fontFeatures: const [FontFeature.tabularFigures()])),
      );
}

/// A conversation's timeline with the floating circle over it: the circle playing with sound that scrolled away keeps
/// playing at the top right with its ring; a tap pauses or resumes it, a swipe to the right puts it away (it stops).
/// Leaving the chat stops whatever circle plays.
/// The ring of a circle as it plays or records. The player tells its place about ten times a second; the ring glides
/// at the screen's refresh between those reports, at the play rate from the last one, easing toward each new report so
/// it neither steps nor drifts, and never runs back (ahead of a late report it waits for it). A jump (a seek, the start
/// again) is followed at once; stopped or paused, it shows the report as it is. With reduced motion it follows the
/// reports only.
class CircleRing extends StatefulWidget {
  const CircleRing(
      {super.key, required this.positionMs, required this.durationMs, required this.running, this.color});

  /// The last reported place and the length, in milliseconds.
  final int positionMs;
  final int durationMs;

  /// The place moves on by itself (playing, recording).
  final bool running;
  final Color? color;

  @override
  State<CircleRing> createState() => _CircleRingState();
}

class _CircleRingState extends State<CircleRing> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_onTick);

  /// The ticker's time at the last frame and at the last report.
  Duration _now = Duration.zero;
  Duration _reportAt = Duration.zero;
  late double _shownMs = widget.positionMs.toDouble();

  /// Not further than this past the last report (one and a half of the player's 100 ms intervals): a player that stops
  /// telling (a stall) is waited for, and the ticker rests until the next report.
  static const _ahead = 150.0;

  /// Further than this from the report: a jump, followed at once.
  static const _jump = 400.0;

  bool get _glides => widget.running && !(MediaQuery.maybeDisableAnimationsOf(context) ?? false);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant CircleRing old) {
    super.didUpdateWidget(old);
    if (old.positionMs != widget.positionMs) _reportAt = _now;
    _sync();
  }

  void _sync() {
    if (!_glides) {
      if (_ticker.isActive) _ticker.stop();
      _shownMs = widget.positionMs.toDouble();
      return;
    }
    if ((widget.positionMs - _shownMs).abs() > _jump) _shownMs = widget.positionMs.toDouble();
    if (!_ticker.isActive) {
      // A ticker counts from zero each start
      _now = Duration.zero;
      _reportAt = Duration.zero;
      unawaited(_ticker.start());
    }
  }

  void _onTick(Duration elapsed) {
    final dt = (elapsed - _now).inMicroseconds / 1000;
    _now = elapsed;
    final since = (elapsed - _reportAt).inMicroseconds / 1000;
    final double target = widget.positionMs + math.min(since, _ahead);
    var shown = _shownMs + dt;
    // Ease toward the report's line (about a tenth of a second to close a gap): no step, no drift
    shown += (target - shown) * (1 - math.exp(-dt / 100));
    if ((target - shown).abs() > _jump) {
      shown = target;
    } else if (shown < _shownMs) {
      // Ahead of a late report: wait for it, never back
      shown = _shownMs;
    }
    if (widget.durationMs > 0) shown = shown.clamp(0.0, widget.durationMs.toDouble());
    setState(() => _shownMs = shown);
    if (since >= _ahead) _ticker.stop();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
      painter: CircleRingPainter(widget.durationMs > 0 ? _shownMs / widget.durationMs : 0, color: widget.color));
}

class CircleFloatHost extends StatefulWidget {
  const CircleFloatHost({super.key, required this.child});
  final Widget child;

  @override
  State<CircleFloatHost> createState() => _CircleFloatHostState();
}

class _CircleFloatHostState extends State<CircleFloatHost> {
  final _hub = CircleHub.instance;

  @override
  void dispose() {
    unawaited(_hub.leave());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(children: [
        Positioned.fill(child: widget.child),
        Positioned(
          top: 8,
          right: 8,
          child: ListenableBuilder(
            listenable: _hub,
            builder: (context, _) {
              final id = _hub.sound;
              final path = _hub.soundPath;
              final player = id == null ? null : _hub.playerOf(id);
              if (!_hub.floating || id == null || path == null || player == null) return const SizedBox.shrink();
              return Dismissible(
                key: ValueKey('circle-floating-$id'),
                direction: DismissDirection.startToEnd,
                onDismissed: (_) => unawaited(_hub.stopSound()),
                child: Semantics(
                  button: true,
                  label: _hub.soundPlaying(id) ? context.l.voicePause : context.l.voicePlay,
                  child: GestureDetector(
                    key: const Key('circle-floating'),
                    onTap: () => unawaited(_hub.tap(id, path)),
                    child: Container(
                      width: floatingCircleSide,
                      height: floatingCircleSide,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        boxShadow: [BoxShadow(color: Color(0x40000000), blurRadius: 12, offset: Offset(0, 4))],
                      ),
                      child: ClipOval(
                        child: Stack(fit: StackFit.expand, children: [
                          const ColoredBox(color: Colors.black),
                          player.view(),
                          if (!player.playing)
                            const Center(child: Icon(Icons.play_arrow_rounded, color: Colors.white, size: 36)),
                          CircleRing(
                              positionMs: player.positionMs, durationMs: player.durationMs, running: player.playing),
                        ]),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ]);
}
