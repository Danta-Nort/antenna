// SPDX-License-Identifier: AGPL-3.0-only
// The brand QR code of "My QR code" and the verify screen (D-171, docs/DESIGN.md "QR codes"): round modules that flow
// into their neighbours, the three finder eyes with softened corners, the brand gradient on white paper (any camera
// reads dark on light, in either theme), and an optional picture in the middle, as Telegram's "My QR code" has. With a
// picture the code is encoded at error correction level Q (25 % may be lost; the picture hides about 3 %); without
// one, level M, like the invite dialog's plain code. Every shape choice here was checked with real decoders
// (TROUBLESHOOTING 2026-11-30): level H, a larger picture, or rounder eyes read worse than the plain code.

import 'package:flutter/material.dart';
import 'package:qr/qr.dart';

import '../../theme/x_theme.dart';
import 'qr_payload.dart';

/// How round the corners of the three finder eyes are, in modules. Scanners that find a code by the corners of its eyes
/// (OpenCV's, used by many Android apps) stop reading it above about half a module: at 0.6 OpenCV missed some sizes and
/// at 2.2 (Telegram's look) every one (docs/TROUBLESHOOTING.md, 2026-11-30).
const brandQrEyeRadius = 0.45;

/// The share of the code's side the middle picture covers: 18 % of the side hides about 3 % of the modules, far inside
/// the 25 % level Q restores. A larger picture (22 %) or clearing the modules around it made more sizes unreadable to
/// OpenCV's detectors with a full invite link (TROUBLESHOOTING 2026-11-30).
const brandQrCenterShare = 0.18;

class BrandQr extends StatelessWidget {
  const BrandQr(this.data, {super.key, this.size = 240, this.center});

  final String data;

  /// The side of the whole card, paper margin included.
  final double size;

  /// A picture in the middle (the person's avatar); `null`: the whole code is modules.
  final Widget? center;

  @override
  Widget build(BuildContext context) {
    final image = QrImage(QrCode(
      // In segments: a short code's alphanumeric runs take 5.5 bits a character (PROTOCOL §29.9)
      payload: qrPayloadFor(data),
      // Q, not H: with a 177-character invite link H needs version 10 (57 modules) where Q fits version 9 (53), and the
      // bigger modules read more reliably than H's extra redundancy helps (TROUBLESHOOTING 2026-11-30).
      errorCorrectLevel: center == null ? QrErrorCorrectLevel.medium : QrErrorCorrectLevel.quartile,
    ));
    // A quiet zone of about two modules on every side, so a camera finds the eyes against the paper.
    final pad = (size / (image.moduleCount + 4) * 2).clamp(12.0, 24.0);
    final inner = size - pad * 2;
    return Semantics(
      image: true,
      container: true,
      child: Container(
        width: size,
        height: size,
        padding: EdgeInsets.all(pad),
        decoration: BoxDecoration(
          color: XColors.qrPaper,
          borderRadius: BorderRadius.circular(XRadius.xxl),
          border: XColors.isDark ? null : Border.all(color: XColors.line),
          boxShadow: XColors.isDark
              ? [BoxShadow(color: XColors.accent.withValues(alpha: 0.30), blurRadius: 32, spreadRadius: -4)]
              : xSoftShadow(),
        ),
        child: Stack(alignment: Alignment.center, children: [
          Positioned.fill(child: CustomPaint(painter: BrandQrPainter(image))),
          if (center != null)
            Container(
              width: inner * brandQrCenterShare,
              height: inner * brandQrCenterShare,
              padding: EdgeInsets.all(inner * 0.012),
              decoration: const BoxDecoration(color: XColors.qrPaper, shape: BoxShape.circle),
              child: ClipOval(child: FittedBox(child: center)),
            ),
        ]),
      ),
    );
  }
}

/// Paints [image]: liquid round modules, softened eyes, the brand gradient. The picture in the middle simply covers
/// the modules under it, on its own white disc.
class BrandQrPainter extends CustomPainter {
  BrandQrPainter(this.image);

  final QrImage image;

  bool _inEye(int r, int c, int n) =>
      (r < 7 && c < 7) || (r < 7 && c >= n - 7) || (r >= n - 7 && c < 7);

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
      if (_inEye(r, c, n)) return false;
      return image.isDark(r, c);
    }

    final path = Path();
    final rad = Radius.circular(cell * 0.5);
    // A little overlap so neighbours join without a hairline seam.
    final o = cell * 0.02;
    for (var r = 0; r < n; r++) {
      for (var c = 0; c < n; c++) {
        if (!dark(r, c)) continue;
        final x = c * cell, y = r * cell;
        path.addRRect(RRect.fromRectAndRadius(Rect.fromLTWH(x, y, cell, cell), rad));
        if (dark(r, c + 1)) path.addRect(Rect.fromLTWH(x + cell / 2, y, cell + o, cell));
        if (dark(r + 1, c)) path.addRect(Rect.fromLTWH(x, y + cell / 2, cell, cell + o));
      }
    }
    canvas.drawPath(path, ink);
    for (final (r, c) in [(0, 0), (0, n - 7), (n - 7, 0)]) {
      _eye(canvas, Offset(c * cell, r * cell), cell, ink);
    }
  }

  /// A finder eye: a 7-module ring and a 3-module pupil, their corners softened by [brandQrEyeRadius] of a module.
  void _eye(Canvas canvas, Offset at, double cell, Paint ink) {
    final r = cell * brandQrEyeRadius;
    final outer = RRect.fromRectAndRadius(at & Size.square(cell * 7), Radius.circular(r));
    final hole = RRect.fromRectAndRadius((at + Offset(cell, cell)) & Size.square(cell * 5), Radius.circular(r * 0.7));
    canvas.drawDRRect(outer, hole, ink);
    final pupil = RRect.fromRectAndRadius((at + Offset(cell * 2, cell * 2)) & Size.square(cell * 3), Radius.circular(r * 0.5));
    canvas.drawRRect(pupil, ink);
  }

  @override
  bool shouldRepaint(BrandQrPainter old) => old.image != image;
}
