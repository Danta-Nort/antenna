// SPDX-License-Identifier: AGPL-3.0-only
// Drawing on a photo in the send review (T-29), as Signal's and the iPhone's markup pen: a finger draws in the chosen
// color, Undo takes back the last line, Done draws the lines into a new copy of the photo (photo_edit.dart, the same
// painter as on screen); Cancel, and Done with nothing drawn, leave the photo as it is.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../state/media.dart';
import 'photo_edit.dart';

/// The pen's colors: white first (it reads on most photos), then black and the bright ones a person marks with.
const markupColors = [
  Color(0xFFFFFFFF),
  Color(0xFF000000),
  Color(0xFFFF3B30),
  Color(0xFFFFCC00),
  Color(0xFF34C759),
  Color(0xFF0A84FF),
];

/// The pen's width, as a fraction of the photo's shorter side.
const markupWidth = 0.012;

/// Opens drawing over the photo at [path]; the edited PNG, or `null` when nothing was drawn or it was cancelled.
Future<Uint8List?> showPhotoMarkup(BuildContext context, String path, {MediaClass? media}) =>
    Navigator.of(context).push<Uint8List>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => PhotoMarkupPage(path: path, media: media),
    ));

class PhotoMarkupPage extends StatefulWidget {
  const PhotoMarkupPage({super.key, required this.path, this.media, this.image});
  final String path;
  final MediaClass? media;

  /// The photo already decoded (tests); decoded from [path] otherwise.
  final ui.Image? image;

  @override
  State<PhotoMarkupPage> createState() => _PhotoMarkupPageState();
}

class _PhotoMarkupPageState extends State<PhotoMarkupPage> {
  ui.Image? _image;
  bool _failed = false;
  bool _busy = false;
  final List<MarkupStroke> _strokes = [];
  List<Offset>? _drawing;
  Color _color = markupColors.first;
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

  Offset _fraction(Offset local) => Offset(
        ((local.dx - _shown.left) / _shown.width).clamp(0.0, 1.0),
        ((local.dy - _shown.top) / _shown.height).clamp(0.0, 1.0),
      );

  void _start(DragStartDetails d) {
    if (_shown.isEmpty || !_shown.inflate(12).contains(d.localPosition)) return;
    final points = [_fraction(d.localPosition)];
    setState(() {
      _drawing = points;
      _strokes.add(MarkupStroke(_color, markupWidth, points));
    });
  }

  void _update(DragUpdateDetails d) {
    final points = _drawing;
    if (points == null) return;
    setState(() => points.add(_fraction(d.localPosition)));
  }

  Future<void> _done() async {
    final image = _image;
    if (image == null || _strokes.isEmpty) {
      Navigator.pop(context);
      return;
    }
    setState(() => _busy = true);
    final png = await renderMarkup(image, List.of(_strokes));
    if (mounted) Navigator.pop(context, png);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final image = _image;
    return Scaffold(
      key: const Key('markup-page'),
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(children: [
          SizedBox(
            height: 56,
            child: Row(children: [
              TextButton(
                key: const Key('markup-cancel'),
                onPressed: () => Navigator.pop(context),
                style: TextButton.styleFrom(foregroundColor: Colors.white, minimumSize: const Size(64, 48)),
                child: Text(l.commonCancel),
              ),
              const Spacer(),
              IconButton(
                key: const Key('markup-undo'),
                tooltip: l.reviewUndo,
                color: Colors.white,
                disabledColor: Colors.white38,
                onPressed: _strokes.isEmpty ? null : () => setState(() => _strokes.removeLast()),
                icon: const Icon(Icons.undo_rounded),
              ),
              TextButton(
                key: const Key('markup-done'),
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
                    final w = image.width.toDouble(), h = image.height.toDouble();
                    final k = math.min(box.maxWidth / w, box.maxHeight / h);
                    _shown = Rect.fromCenter(
                        center: Offset(box.maxWidth / 2, box.maxHeight / 2), width: w * k, height: h * k);
                    return GestureDetector(
                      key: const Key('markup-area'),
                      behavior: HitTestBehavior.opaque,
                      // The corner or the line starts where the finger went down, not where the drag was recognized
                      dragStartBehavior: DragStartBehavior.down,
                      onPanStart: _start,
                      onPanUpdate: _update,
                      onPanEnd: (_) => _drawing = null,
                      child: Stack(children: [
                        Positioned.fromRect(
                          rect: _shown,
                          child: CustomPaint(
                            foregroundPainter: _StrokesPainter(List.of(_strokes), _strokes.fold(0, (n, s) => n + s.points.length)),
                            child: RawImage(image: image, fit: BoxFit.fill),
                          ),
                        ),
                      ]),
                    );
                  }),
          ),
          SizedBox(
            height: 72,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              for (final (i, c) in markupColors.indexed)
                Semantics(
                  selected: c == _color,
                  button: true,
                  child: InkResponse(
                    key: Key('markup-color-$i'),
                    radius: 24,
                    onTap: () => setState(() => _color = c),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: c,
                          shape: BoxShape.circle,
                          border: Border.all(color: c == _color ? Colors.white : Colors.white38, width: c == _color ? 3 : 1),
                        ),
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ]),
      ),
    );
  }
}

class _StrokesPainter extends CustomPainter {
  _StrokesPainter(this.strokes, this.points);
  final List<MarkupStroke> strokes;

  /// How many points are drawn: a new point repaints.
  final int points;

  @override
  void paint(Canvas canvas, Size size) => paintStrokes(canvas, size, strokes);

  @override
  bool shouldRepaint(_StrokesPainter old) => old.points != points || old.strokes.length != strokes.length;
}
