// SPDX-License-Identifier: AGPL-3.0-only
// Crop and rotate in the send review (T-29), as the iPhone's Photos and Signal do it: the whole photo with a frame over
// it, a corner of the frame dragged to cut, the inside dragged to move it, Rotate turns the photo a quarter to the
// left, Reset brings back the photo as it was picked. Done draws the cut as a new copy (photo_edit.dart); Cancel and
// Done with nothing changed leave the photo as it is.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/media.dart';
import 'photo_edit.dart';

/// The smallest cut, as a fraction of the photo's side.
const _minCrop = 0.1;

/// How near a corner a touch takes that corner (logical pixels): a big target, as the iPhone's frame has.
const _cornerReach = 36.0;

/// Opens crop and rotate over the photo at [path]; the edited PNG, or `null` when nothing changed or it was cancelled.
Future<Uint8List?> showPhotoCrop(BuildContext context, String path, {MediaClass? media}) =>
    Navigator.of(context).push<Uint8List>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => PhotoCropPage(path: path, media: media),
    ));

class PhotoCropPage extends StatefulWidget {
  const PhotoCropPage({super.key, required this.path, this.media, this.image});
  final String path;
  final MediaClass? media;

  /// The photo already decoded (tests); decoded from [path] otherwise.
  final ui.Image? image;

  @override
  State<PhotoCropPage> createState() => _PhotoCropPageState();
}

enum _Drag { none, move, topLeft, topRight, bottomLeft, bottomRight }

class _PhotoCropPageState extends State<PhotoCropPage> {
  ui.Image? _image;
  bool _failed = false;
  bool _busy = false;
  int _turns = 0;
  Rect _crop = const Rect.fromLTRB(0, 0, 1, 1);
  _Drag _drag = _Drag.none;

  /// Where the turned photo is drawn in the editing area, in its coordinates.
  Rect _shown = Rect.zero;

  @override
  void initState() {
    super.initState();
    final given = widget.image;
    if (given != null) {
      _image = given;
    } else {
      unawaited(decodeForEdit(widget.path, media: widget.media).then((img) {
        if (!mounted) {
          img?.dispose();
          return;
        }
        setState(() {
          _image = img;
          _failed = img == null;
        });
      }));
    }
  }

  @override
  void dispose() {
    if (widget.image == null) _image?.dispose();
    super.dispose();
  }

  bool get _changed => _turns != 0 || _crop != const Rect.fromLTRB(0, 0, 1, 1);

  void _rotate() => setState(() {
        _turns = (_turns + 3) % 4;
        _crop = cropTurnedLeft(_crop);
      });

  void _reset() => setState(() {
        _turns = 0;
        _crop = const Rect.fromLTRB(0, 0, 1, 1);
      });

  Future<void> _done() async {
    final image = _image;
    if (image == null || !_changed) {
      Navigator.pop(context);
      return;
    }
    setState(() => _busy = true);
    final png = await renderCropped(image, quarterTurns: _turns, crop: _crop);
    if (mounted) Navigator.pop(context, png);
  }

  Offset _fraction(Offset local) => Offset(
        ((local.dx - _shown.left) / _shown.width).clamp(0.0, 1.0),
        ((local.dy - _shown.top) / _shown.height).clamp(0.0, 1.0),
      );

  void _start(DragStartDetails d) {
    final p = d.localPosition;
    Offset at(double fx, double fy) => Offset(_shown.left + fx * _shown.width, _shown.top + fy * _shown.height);
    final corners = {
      _Drag.topLeft: at(_crop.left, _crop.top),
      _Drag.topRight: at(_crop.right, _crop.top),
      _Drag.bottomLeft: at(_crop.left, _crop.bottom),
      _Drag.bottomRight: at(_crop.right, _crop.bottom),
    };
    var best = _Drag.none;
    var near = _cornerReach;
    for (final e in corners.entries) {
      final dist = (e.value - p).distance;
      if (dist <= near) {
        near = dist;
        best = e.key;
      }
    }
    final inside = Rect.fromLTRB(at(_crop.left, 0).dx, at(0, _crop.top).dy, at(_crop.right, 0).dx, at(0, _crop.bottom).dy);
    _drag = best != _Drag.none ? best : (inside.contains(p) ? _Drag.move : _Drag.none);
  }

  void _update(DragUpdateDetails d) {
    if (_drag == _Drag.none || _shown.isEmpty) return;
    final f = _fraction(d.localPosition);
    var c = _crop;
    switch (_drag) {
      case _Drag.move:
        final dx = d.delta.dx / _shown.width, dy = d.delta.dy / _shown.height;
        final nx = (c.left + dx).clamp(0.0, 1 - c.width), ny = (c.top + dy).clamp(0.0, 1 - c.height);
        c = Rect.fromLTWH(nx, ny, c.width, c.height);
      case _Drag.topLeft:
        c = Rect.fromLTRB(math.min(f.dx, c.right - _minCrop), math.min(f.dy, c.bottom - _minCrop), c.right, c.bottom);
      case _Drag.topRight:
        c = Rect.fromLTRB(c.left, math.min(f.dy, c.bottom - _minCrop), math.max(f.dx, c.left + _minCrop), c.bottom);
      case _Drag.bottomLeft:
        c = Rect.fromLTRB(math.min(f.dx, c.right - _minCrop), c.top, c.right, math.max(f.dy, c.top + _minCrop));
      case _Drag.bottomRight:
        c = Rect.fromLTRB(c.left, c.top, math.max(f.dx, c.left + _minCrop), math.max(f.dy, c.top + _minCrop));
      case _Drag.none:
        return;
    }
    setState(() => _crop = c);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final image = _image;
    return Scaffold(
      key: const Key('crop-page'),
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(children: [
          SizedBox(
            height: 56,
            child: Row(children: [
              TextButton(
                key: const Key('crop-cancel'),
                onPressed: () => Navigator.pop(context),
                style: TextButton.styleFrom(foregroundColor: Colors.white, minimumSize: const Size(64, 48)),
                child: Text(l.commonCancel),
              ),
              const Spacer(),
              TextButton(
                key: const Key('crop-done'),
                onPressed: image == null || _busy ? null : () => unawaited(_done()),
                style: TextButton.styleFrom(foregroundColor: Colors.white, minimumSize: const Size(64, 48)),
                child: Text(l.commonDone, style: const TextStyle(fontWeight: FontWeight.w600)),
              ),
            ]),
          ),
          Expanded(
            child: image == null
                ? Center(
                    child: _failed
                        ? Text(l.reviewEditFailed, style: const TextStyle(color: Colors.white70))
                        : const CircularProgressIndicator(color: Colors.white),
                  )
                : LayoutBuilder(builder: (context, box) {
                    final turned = turnedSize(image, _turns);
                    final area = Rect.fromLTWH(24, 24, box.maxWidth - 48, box.maxHeight - 48);
                    final k = math.min(area.width / turned.width, area.height / turned.height);
                    final size = Size(turned.width * k, turned.height * k);
                    _shown = Rect.fromCenter(center: area.center, width: size.width, height: size.height);
                    return GestureDetector(
                      key: const Key('crop-area'),
                      behavior: HitTestBehavior.opaque,
                      // The corner or the line starts where the finger went down, not where the drag was recognized
                      dragStartBehavior: DragStartBehavior.down,
                      onPanStart: _start,
                      onPanUpdate: _update,
                      onPanEnd: (_) => _drag = _Drag.none,
                      child: Stack(children: [
                        Positioned.fromRect(
                          rect: _shown,
                          child: SizedBox.expand(
                            key: const Key('crop-image'),
                            child: RotatedBox(
                              quarterTurns: _turns,
                              child: RawImage(image: image, fit: BoxFit.fill),
                            ),
                          ),
                        ),
                        Positioned.fill(child: CustomPaint(painter: _FramePainter(_shown, _crop))),
                      ]),
                    );
                  }),
          ),
          SizedBox(
            height: 64,
            child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              IconButton(
                key: const Key('crop-rotate'),
                tooltip: l.reviewRotate,
                iconSize: 28,
                color: Colors.white,
                onPressed: image == null ? null : _rotate,
                icon: const Icon(Icons.rotate_90_degrees_ccw_outlined),
              ),
              TextButton(
                key: const Key('crop-reset'),
                onPressed: _changed ? _reset : null,
                style: TextButton.styleFrom(
                    foregroundColor: Colors.white, disabledForegroundColor: Colors.white38, minimumSize: const Size(64, 48)),
                child: Text(l.reviewReset),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// The dimmed outside of the cut, its frame, and the corner marks a finger takes.
class _FramePainter extends CustomPainter {
  _FramePainter(this.shown, this.crop);
  final Rect shown;
  final Rect crop;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTRB(shown.left + crop.left * shown.width, shown.top + crop.top * shown.height,
        shown.left + crop.right * shown.width, shown.top + crop.bottom * shown.height);
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(shown)
      ..addRect(r);
    canvas
      ..drawPath(outside, Paint()..color = const Color(0x99000000))
      ..drawRect(r, Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5);
    // The thirds, as the iPhone shows them while cropping
    final thin = Paint()
      ..color = const Color(0x66FFFFFF)
      ..strokeWidth = 0.75;
    for (var k = 1; k < 3; k++) {
      final x = r.left + r.width * k / 3, y = r.top + r.height * k / 3;
      canvas
        ..drawLine(Offset(x, r.top), Offset(x, r.bottom), thin)
        ..drawLine(Offset(r.left, y), Offset(r.right, y), thin);
    }
    final mark = Paint()
      ..color = Colors.white
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.square;
    const len = 18.0;
    for (final (c, dx, dy) in [
      (r.topLeft, 1.0, 1.0),
      (r.topRight, -1.0, 1.0),
      (r.bottomLeft, 1.0, -1.0),
      (r.bottomRight, -1.0, -1.0),
    ]) {
      canvas
        ..drawLine(c, c.translate(len * dx, 0), mark)
        ..drawLine(c, c.translate(0, len * dy), mark);
    }
  }

  @override
  bool shouldRepaint(_FramePainter old) => old.shown != shown || old.crop != crop;
}
