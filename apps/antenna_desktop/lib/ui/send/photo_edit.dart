// SPDX-License-Identifier: AGPL-3.0-only
// The send review's photo edits (T-29): crop and rotate, and drawing on the photo. Each edit is drawn again by the
// engine (a `PictureRecorder`, as the profile photo's crop step does) and encoded as a PNG: pixels only, so the edited
// copy carries nothing of the original's metadata, and the picked file itself is never written. The same painter
// draws the strokes on screen and into the copy, so what is sent is what was drawn.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../state/media.dart';
import '../files/photo_thumb.dart' show loadOwnPhotoBytes;
import '../pictures/photo_crop.dart' show decodePhoto;

/// The shorter side an edited photo keeps at most (a 12-megapixel photo whole; a larger one comes out that size).
const editMaxShort = 3072;

/// The owner's own photo at [path] decoded for editing (a camera photo through the OS's decoders, as the viewer shows
/// it), or `null` when there is nothing here that can decode it.
Future<ui.Image?> decodeForEdit(String path, {MediaClass? media}) async {
  final bytes = await loadOwnPhotoBytes(path, media: media);
  if (bytes == null) return null;
  try {
    return await decodePhoto(bytes, maxShort: editMaxShort);
  } on Object catch (e) {
    debugPrint('edit: not decoded: ${e.runtimeType}');
    return null;
  }
}

/// The size of [image] turned by [quarterTurns] clockwise.
Size turnedSize(ui.Image image, int quarterTurns) => quarterTurns.isOdd
    ? Size(image.height.toDouble(), image.width.toDouble())
    : Size(image.width.toDouble(), image.height.toDouble());

/// [crop] (a fraction of the picture, 0…1 on both axes) after the picture turns a quarter counter-clockwise.
Rect cropTurnedLeft(Rect crop) => Rect.fromLTRB(crop.top, 1 - crop.right, crop.bottom, 1 - crop.left);

/// [image] turned by [quarterTurns] clockwise and cut to [crop] (fractions of the turned picture), as a PNG.
Future<Uint8List> renderCropped(ui.Image image, {required int quarterTurns, required Rect crop}) async {
  final turned = turnedSize(image, quarterTurns);
  final out = Rect.fromLTRB(crop.left * turned.width, crop.top * turned.height, crop.right * turned.width,
      crop.bottom * turned.height);
  final w = math.max(1, out.width.round());
  final h = math.max(1, out.height.round());
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec)..translate(-out.left, -out.top);
  _turn(canvas, image, quarterTurns);
  canvas.drawImage(image, Offset.zero, Paint()..filterQuality = FilterQuality.high);
  return _png(rec.endRecording(), w, h);
}

/// Places [image]'s pixels turned by [quarterTurns] clockwise at the canvas's origin.
void _turn(Canvas canvas, ui.Image image, int quarterTurns) {
  final w = image.width.toDouble(), h = image.height.toDouble();
  switch (quarterTurns % 4) {
    case 1:
      canvas
        ..translate(h, 0)
        ..rotate(math.pi / 2);
    case 2:
      canvas
        ..translate(w, h)
        ..rotate(math.pi);
    case 3:
      canvas
        ..translate(0, w)
        ..rotate(3 * math.pi / 2);
  }
}

/// One line drawn with a finger: its points as fractions of the picture, its width as a fraction of the picture's
/// shorter side.
@immutable
final class MarkupStroke {
  const MarkupStroke(this.color, this.width, this.points);
  final Color color;
  final double width;
  final List<Offset> points;
}

/// Draws [strokes] over a picture of [size].
void paintStrokes(Canvas canvas, Size size, List<MarkupStroke> strokes) {
  final short = math.min(size.width, size.height);
  for (final s in strokes) {
    final paint = Paint()
      ..color = s.color
      ..strokeWidth = s.width * short
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true;
    final pts = [for (final p in s.points) Offset(p.dx * size.width, p.dy * size.height)];
    if (pts.isEmpty) continue;
    if (pts.length == 1) {
      canvas.drawCircle(pts.single, paint.strokeWidth / 2, paint..style = PaintingStyle.fill);
      continue;
    }
    final path = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (final p in pts.skip(1)) {
      path.lineTo(p.dx, p.dy);
    }
    canvas.drawPath(path, paint);
  }
}

/// [image] with [strokes] drawn over it, as a PNG of the same size.
Future<Uint8List> renderMarkup(ui.Image image, List<MarkupStroke> strokes) async {
  final size = Size(image.width.toDouble(), image.height.toDouble());
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec)..drawImage(image, Offset.zero, Paint()..filterQuality = FilterQuality.high);
  paintStrokes(canvas, size, strokes);
  return _png(rec.endRecording(), image.width, image.height);
}

Future<Uint8List> _png(ui.Picture picture, int w, int h) async {
  final out = await picture.toImage(w, h);
  picture.dispose();
  try {
    final data = await out.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) throw StateError('png encoding failed');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } finally {
    out.dispose();
  }
}

/// The name of an edited copy of [name]: the same name as a PNG (what the copy is).
String editedName(String name) {
  final dot = name.lastIndexOf('.');
  return '${dot > 0 ? name.substring(0, dot) : name}.png';
}
