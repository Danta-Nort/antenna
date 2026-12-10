// SPDX-License-Identifier: AGPL-3.0-only
// The QR card of "My QR code" (the owner 2026-12-01, StillQR's look): a white card with the code in round dots, the
// Antenna mark in a hole in the middle, and my @name under the code. When the card appears, a glowing outline draws
// itself around it like a loading ring; then the glow breathes, very slowly and softly, so the code looks alive, and
// after a while it rests. With Reduce Motion the outline is simply there, its glow still.
//
// Density (the owner, the same day: ours was far too dense): error correction H, for the hole, and the smallest QR
// version from 4 that holds the payload; a short link of up to 58 characters is version 6 (41 modules a side), and 60
// characters is version 7 (45). The hole clears about 4 % of the modules, far inside the 30 % that H restores. The
// finder eyes keep corners of at most [brandQrEyeRadius] of a module: rounder eyes are what OpenCV's detectors fail on
// (docs/TROUBLESHOOTING.md, 2026-11-30).
//
// Cost per frame: the code and the card are painted once into their own layer; each frame repaints only the outline
// (one path with a blur) and the small mark.

import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';
import 'package:qr/qr.dart';

import '../../theme/logo_geometry.dart';
import '../../theme/x_theme.dart';
import 'brand_qr.dart' show brandQrEyeRadius;
import 'qr_payload.dart';

/// The smallest QR version the card draws: below it a short link would make a code too coarse to look like one.
const liveQrMinVersion = 4;

/// The quiet zone inside the card, in modules (the standard asks 4; the card's white goes on past it).
const liveQrQuiet = 3;

/// How long the outline takes to draw itself.
const liveQrDraw = Duration(milliseconds: 1400);

/// One slow breath of the glow.
const liveQrBreath = Duration(milliseconds: 4500);

/// How many breaths before the glow rests: about half a minute, long enough to show the code to someone.
const liveQrBreaths = 7;

/// The code for [data]: level H, version [liveQrMinVersion] or the smallest above it that holds [data]. In segments
/// ([qrPayloadFor]): the short code (PROTOCOL §29.9, 78 upper-case characters) is then version 6, not 8.
QrCode liveQrCode(String data) => QrCode(
      payload: qrPayloadFor(data),
      errorCorrectLevel: QrErrorCorrectLevel.high,
      minTypeNumber: liveQrMinVersion,
    );

/// The side of the hole in the middle, in modules: an odd number about a quarter of the code, at least 7.
int liveQrHole(int moduleCount) {
  var d = (moduleCount * 0.22).round();
  if (d.isEven) d += 1;
  return math.max(7, d);
}

/// The modules the hole clears: those whose centre falls inside its circle. The finder eyes are never cleared.
bool liveQrInHole(int r, int c, int n) {
  final d = liveQrHole(n);
  final mid = (n - 1) / 2;
  final dr = r - mid, dc = c - mid;
  return dr * dr + dc * dc <= (d / 2) * (d / 2);
}

/// The card: the code, the mark in its hole, [label] under it, and the living outline around it.
class LiveQrCard extends StatefulWidget {
  const LiveQrCard({super.key, required this.data, required this.width, this.label});

  final String data;

  /// The card's width; the outline's glow takes [liveQrGlowRoom] more on every side.
  final double width;

  /// My @name, under the code, in the code's ink.
  final String? label;

  @override
  State<LiveQrCard> createState() => _LiveQrCardState();
}

/// Room around the card for the glow.
const liveQrGlowRoom = 24.0;

class _LiveQrCardState extends State<LiveQrCard> with TickerProviderStateMixin {
  late final AnimationController _draw = AnimationController(vsync: this, duration: liveQrDraw);
  late final AnimationController _breath = AnimationController(vsync: this, duration: liveQrBreath * liveQrBreaths);
  late QrImage _image = QrImage(liveQrCode(widget.data));
  bool _still = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (still != _still || (!_draw.isAnimating && _draw.value == 0)) {
      _still = still;
      _start();
    }
  }

  @override
  void didUpdateWidget(LiveQrCard old) {
    super.didUpdateWidget(old);
    if (old.data != widget.data) {
      _image = QrImage(liveQrCode(widget.data));
      // A new code draws its outline again
      _start();
    }
  }

  void _start() {
    if (_still) {
      _draw.value = 1;
      _breath.value = 1;
      return;
    }
    _breath.value = 0;
    _draw.forward(from: 0).whenCompleteOrCancel(() {
      if (mounted && !_still) _breath.forward(from: 0);
    });
  }

  @override
  void dispose() {
    _draw.dispose();
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.width;
    final n = _image.moduleCount;
    final cell = w / (n + liveQrQuiet * 2);
    final pad = cell * liveQrQuiet;
    final label = widget.label;
    final labelStyle = TextStyle(
      fontFamily: XFonts.sans,
      fontWeight: FontWeight.w600,
      fontSize: XType.h2,
      height: 1.2,
      color: XColors.qrBrandFrom,
    );
    final card = Container(
      width: w,
      decoration: BoxDecoration(
        color: XColors.qrPaper,
        borderRadius: BorderRadius.circular(w * 0.1),
        boxShadow: XColors.isDark
            ? null
            : [BoxShadow(color: XColors.shadow.withValues(alpha: 0.10), blurRadius: 32, offset: const Offset(0, 12))],
      ),
      padding: EdgeInsets.only(bottom: label == null ? 0 : pad * 0.9),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        SizedBox.square(
          dimension: w,
          child: Padding(
            padding: EdgeInsets.all(pad),
            child: Stack(fit: StackFit.expand, children: [
              RepaintBoundary(
                child: CustomPaint(key: const Key('my-qr-code'), painter: LiveQrPainter(_image)),
              ),
              Center(
                child: SizedBox.square(
                  dimension: cell * (liveQrHole(n) - 1.2),
                  child: RepaintBoundary(
                    child: CustomPaint(painter: _MarkPainter(draw: _draw, breath: _breath)),
                  ),
                ),
              ),
            ]),
          ),
        ),
        if (label != null)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: pad),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(label, key: const Key('my-qr-username'), maxLines: 1, style: labelStyle),
            ),
          ),
      ]),
    );
    return Semantics(
      image: true,
      container: true,
      child: Padding(
        padding: const EdgeInsets.all(liveQrGlowRoom),
        child: CustomPaint(
          key: const Key('my-qr-glow'),
          painter: _GlowPainter(draw: _draw, breath: _breath, radius: w * 0.1, dark: XColors.isDark, color: _glow),
          child: card,
        ),
      ),
    );
  }

  /// The brand blue in the light theme; its lighter form, which glows on the dark page, in the dark theme.
  Color get _glow => XColors.isDark ? XColors.accent : XColors.accentFill;
}

/// How strong the glow is now, 0…1: it grows while the outline draws, then breathes slowly around its middle, and
/// the breaths fade into the rest over the last one, so the end is not a jump. At rest (and with Reduce Motion) 0.5.
double liveQrGlow(double drawn, double breath) {
  if (drawn < 1) return 0.5 * Curves.easeOut.transform(drawn);
  final wave = math.sin(2 * math.pi * breath * liveQrBreaths);
  return 0.5 + 0.45 * wave * _breathing(breath);
}

/// How much of the breath shows: rising over the first one, fading over the last.
double _breathing(double breath) {
  final cycles = breath * liveQrBreaths;
  return math.min(1.0, math.min(cycles, liveQrBreaths - cycles)).clamp(0.0, 1.0);
}

/// The outline: drawn clockwise from the top centre like a loading ring, then breathing.
class _GlowPainter extends CustomPainter {
  _GlowPainter({
    required this.draw,
    required this.breath,
    required this.radius,
    required this.dark,
    required this.color,
  }) : super(repaint: Listenable.merge([draw, breath]));

  final Animation<double> draw;
  final Animation<double> breath;
  final double radius;
  final bool dark;
  final Color color;

  /// The card's outline as one path that starts and ends at the top centre and runs clockwise.
  static Path outline(Rect r, double rad) {
    final cx = r.center.dx;
    return Path()
      ..moveTo(cx, r.top)
      ..lineTo(r.right - rad, r.top)
      ..arcToPoint(Offset(r.right, r.top + rad), radius: Radius.circular(rad))
      ..lineTo(r.right, r.bottom - rad)
      ..arcToPoint(Offset(r.right - rad, r.bottom), radius: Radius.circular(rad))
      ..lineTo(r.left + rad, r.bottom)
      ..arcToPoint(Offset(r.left, r.bottom - rad), radius: Radius.circular(rad))
      ..lineTo(r.left, r.top + rad)
      ..arcToPoint(Offset(r.left + rad, r.top), radius: Radius.circular(rad))
      ..close();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = Curves.easeInOutCubic.transform(draw.value);
    if (t <= 0) return;
    final rect = (Offset.zero & size).inflate(3);
    final full = outline(rect, radius + 3);
    final PathMetric metric = full.computeMetrics().first;
    final drawn = t >= 1 ? full : metric.extractPath(0, metric.length * t);
    final g = liveQrGlow(draw.value, breath.value);
    // The halo: wide and soft; brighter on the dark page, where it reads as light
    final halo = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 10 + 8 * g
      ..color = color.withValues(alpha: (dark ? 0.30 : 0.18) + (dark ? 0.30 : 0.20) * g)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, 10 + 8 * g);
    canvas.drawPath(drawn, halo);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2
      ..color = color.withValues(alpha: dark ? 0.85 : 0.70);
    canvas.drawPath(drawn, line);
    // The head of the ring while it draws: a brighter point
    if (t < 1) {
      final head = metric.getTangentForOffset(metric.length * t)?.position;
      if (head != null) {
        canvas.drawCircle(
            head,
            6,
            Paint()
              ..color = color.withValues(alpha: 0.9 * (1 - t * 0.5))
              ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6));
      }
    }
  }

  @override
  bool shouldRepaint(_GlowPainter old) => old.radius != radius || old.dark != dark || old.color != color;
}

/// The mark in the hole: the white Antenna mark on a brand disc; its rings of dashes light up in turn with the
/// glow's breath, like a signal going out, and the whole mark comes in as the outline draws.
class _MarkPainter extends CustomPainter {
  _MarkPainter({required this.draw, required this.breath}) : super(repaint: Listenable.merge([draw, breath]));

  final Animation<double> draw;
  final Animation<double> breath;

  @override
  void paint(Canvas canvas, Size size) {
    final side = size.shortestSide;
    final c = size.center(Offset.zero);
    final appear = Curves.easeOut.transform(draw.value);
    final disc = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [XColors.qrBrandFrom, XColors.qrBrandTo],
      ).createShader(Rect.fromCircle(center: c, radius: side / 2));
    canvas.drawCircle(c, side / 2, disc);

    // The breath's phase: rings light up from the inside out
    final cycles = breath.value * liveQrBreaths;
    final amp = draw.value < 1 ? 0.0 : _breathing(breath.value);
    double ring(double delay) => 1 - 0.5 * amp * (0.5 - 0.5 * math.cos(2 * math.pi * (cycles - delay)));

    final b = LogoGeometry.bounds;
    final w = b[2] - b[0], h = b[3] - b[1];
    final markH = side * 0.62;
    final s = markH / h;
    canvas.save();
    canvas.translate(c.dx - w * s / 2, c.dy - markH / 2 + side * 0.01);
    canvas.scale(s);
    canvas.translate(-b[0], -b[1]);
    Paint stroke(double alpha, double width) => Paint()
      ..color = XColors.markOnBrand.withValues(alpha: alpha * appear)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = width
      ..isAntiAlias = true;
    // The first ten arcs are the outer ring of dashes, the last six the inner one
    for (var i = 0; i < LogoGeometry.arcs.length; i++) {
      final a = LogoGeometry.arcs[i];
      final p = Path()
        ..moveTo(a[0], a[1])
        ..arcToPoint(Offset(a[2], a[3]), radius: Radius.circular(a[4]), clockwise: a[5] == 1);
      canvas.drawPath(p, stroke(ring(i < 10 ? 0.25 : 0), LogoGeometry.stroke));
    }
    final tower = Path();
    for (final l in LogoGeometry.lines) {
      tower
        ..moveTo(l[0], l[1])
        ..lineTo(l[2], l[3]);
    }
    canvas.drawPath(tower, stroke(1, LogoGeometry.stroke));
    final bar = Path();
    for (final l in LogoGeometry.crossbar) {
      bar
        ..moveTo(l[0], l[1])
        ..lineTo(l[2], l[3]);
    }
    canvas.drawPath(bar, stroke(1, LogoGeometry.crossbarStroke));
    final dot = LogoGeometry.circle;
    canvas.drawCircle(Offset(dot[0], dot[1]), dot[2], Paint()..color = XColors.markOnBrand.withValues(alpha: appear));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MarkPainter old) => false;
}

/// Paints [image] as StillQR's "rounded" code: every dark module is a square whose corners are rounded where it has no
/// neighbour on either side of the corner, so a lone module is a dot and runs are rounded at their ends. The eyes are
/// rings with softened corners; the hole in the middle stays white.
class LiveQrPainter extends CustomPainter {
  LiveQrPainter(this.image);

  final QrImage image;

  bool _inEye(int r, int c, int n) => (r < 7 && c < 7) || (r < 7 && c >= n - 7) || (r >= n - 7 && c < 7);

  @override
  void paint(Canvas canvas, Size size) {
    final n = image.moduleCount;
    final cell = size.width / n;
    final ink = Paint()
      ..isAntiAlias = true
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [XColors.qrBrandFrom, XColors.qrBrandTo],
      ).createShader(Offset.zero & size);
    bool dark(int r, int c) {
      if (r < 0 || c < 0 || r >= n || c >= n) return false;
      if (_inEye(r, c, n) || liveQrInHole(r, c, n)) return false;
      return image.isDark(r, c);
    }

    final round = Radius.circular(cell * 0.5);
    final path = Path();
    for (var r = 0; r < n; r++) {
      for (var c = 0; c < n; c++) {
        if (!dark(r, c)) continue;
        final up = dark(r - 1, c), down = dark(r + 1, c), left = dark(r, c - 1), right = dark(r, c + 1);
        path.addRRect(RRect.fromRectAndCorners(
          Rect.fromLTWH(c * cell, r * cell, cell, cell),
          topLeft: up || left ? Radius.zero : round,
          topRight: up || right ? Radius.zero : round,
          bottomLeft: down || left ? Radius.zero : round,
          bottomRight: down || right ? Radius.zero : round,
        ));
      }
    }
    canvas.drawPath(path, ink);
    for (final (r, c) in [(0, 0), (0, n - 7), (n - 7, 0)]) {
      final at = Offset(c * cell, r * cell);
      final k = cell * brandQrEyeRadius;
      final outer = RRect.fromRectAndRadius(at & Size.square(cell * 7), Radius.circular(k));
      final hole = RRect.fromRectAndRadius((at + Offset(cell, cell)) & Size.square(cell * 5), Radius.circular(k * 0.7));
      canvas.drawDRRect(outer, hole, ink);
      final pupil = RRect.fromRectAndRadius((at + Offset(cell * 2, cell * 2)) & Size.square(cell * 3), Radius.circular(k));
      canvas.drawRRect(pupil, ink);
    }
  }

  @override
  bool shouldRepaint(LiveQrPainter old) => old.image != image;
}
