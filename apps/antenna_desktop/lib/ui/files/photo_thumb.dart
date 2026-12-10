// SPDX-License-Identifier: AGPL-3.0-only
// The one photo thumbnail (T-33, docs/CHECKLIST.md "Media"). Every place that shows a photo small draws it here: the
// composer's square and chip, a Send under way, a bubble and an album tile, Note to Self, the viewer's strip. A photo of
// either kind ([MediaClass.isPhoto], the one classifier) is a picture in all of them; how it is decoded is decided
// here and only here, so no place can pick its own subset of "photos" again (a HEIC in the composer was a file row
// while the album showed it: the composer took `MediaClass.picture` only). `media_classifier_guard_test.dart` fails on
// a `MediaClass.picture` check anywhere else.
//
// - A chat's file ([PhotoThumb.chat]): only what may be shown of it, from [loadImageBytes] (a received picture's safe
//   preview, a sent one's preview copy, a camera photo through the D-165 gate). The rules of what may be shown stay
//   there; this widget only draws the pixels.
// - The owner's own file on this device ([PhotoThumb.file]: the composer, a Send under way, Note to Self): a picture
//   the engine decodes from the file; a camera photo (HEIC, HEIF, AVIF) and a picture too large to read whole go to
//   the OS's decoders ([MediaShow], ImageIO reads only what a small copy needs).
//
// Either way the pixels are decoded at the size they are drawn (the shorter side covering the box, never enlarged),
// never at the photo's own: a 48-megapixel photo in a 72-point square is about 216 pixels wide in memory. A photo
// with nothing to show (no decoder here, a decode that failed) is a quiet photo tile, never a file row.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../host/media_show.dart';
import '../../protocol/x_control.dart';
import '../../state/media.dart';
import '../../theme/x_theme.dart';
import 'image_thumbnail.dart';

/// A picture of the owner's own larger than this is decoded by the OS where it has decoders (it reads only what the
/// small copy needs); below it, and where there are no OS decoders, the engine decodes it from the file at the drawn
/// size.
const ownPictureEngineLimit = 32 << 20;

/// What shows while there are no pixels yet ([loading]) or none at all.
typedef PhotoPlaceholderBuilder = Widget Function(BuildContext context, bool loading);

/// The quiet photo tile: a photo mark on the window's second background.
Widget quietPhotoTile(BuildContext context, bool loading) => ColoredBox(
      color: XColors.bg2,
      child: Center(child: Icon(Icons.image_outlined, size: 24, color: XColors.textMute)),
    );

/// The one photo thumbnail: [width] × [height] (cover); with no [height] (a single photo of a file kept here), the
/// picture's own aspect within the caller's bounds.
class PhotoThumb extends StatefulWidget {
  /// The owner's own photo at [path] (the composer, a Send under way, Note to Self). [media]: its class when the caller
  /// has it (typed from its first bytes otherwise); [size]: its bytes when known.
  const PhotoThumb.file(String this.path,
      {super.key,
      this.media,
      this.size,
      required this.width,
      this.height,
      this.imageKey,
      this.placeholder = quietPhotoTile})
      : f = null,
        onNone = null;

  /// A chat's file [f]: only what may be shown of it ([loadImageBytes]). [onNone]: what shows when, after all, there
  /// is nothing it may show (the check is done and no picture came).
  const PhotoThumb.chat(FileInfo this.f,
      {super.key,
      required this.width,
      required double this.height,
      this.imageKey,
      this.onNone,
      this.placeholder = quietPhotoTile})
      : path = null,
        media = null,
        size = null;

  final String? path;
  final MediaClass? media;
  final int? size;
  final FileInfo? f;
  final double width;
  final double? height;

  /// The key of the picture itself, once there is something to decode.
  final Key? imageKey;
  final PhotoPlaceholderBuilder placeholder;
  final WidgetBuilder? onNone;

  @override
  State<PhotoThumb> createState() => _PhotoThumbState();
}

class _PhotoThumbState extends State<PhotoThumb> {
  /// The bytes to draw, when they come from [loadImageBytes] or the OS; `null` for a picture the engine reads itself.
  Future<Uint8List?>? _future;

  /// The last bytes drawn: kept while a new size is decoded, so a tile that moves to another album row never blinks.
  Uint8List? _shown;

  /// The engine decodes this own picture from its file.
  bool _engine = false;

  /// The side the current copy was asked at (`null`: nothing asked yet).
  int? _px;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A chat's file is asked once (its bytes are what may be shown, at their own size); an own photo again when the
    // tile's side in physical pixels changes step
    final px = _decodeSide(context, widget.width, widget.height);
    if (_px == null || (widget.f == null && _px != px)) _load(px);
  }

  @override
  void didUpdateWidget(covariant PhotoThumb old) {
    super.didUpdateWidget(old);
    final f = widget.f;
    final changed = f != null
        ? old.f?.id != f.id || old.f?.state != f.state
        : old.path != widget.path || old.width != widget.width || old.height != widget.height;
    if (changed) _load(_decodeSide(context, widget.width, widget.height));
  }

  void _load(int px) {
    _px = px;
    final f = widget.f;
    if (f != null) {
      _future = loadImageBytes(context, f);
      return;
    }
    final path = widget.path!;
    final kind = widget.media ?? mediaClassOfPath(path);
    final os = MediaShow.instance;
    _engine = kind == MediaClass.picture && (os == null || _bytesOf(path, widget.size) <= ownPictureEngineLimit);
    _future = _engine || !kind.isPhoto || os == null ? null : _osThumb(os, path, px);
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.width;
    final h = widget.height;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2;
    Widget box(Widget child) => SizedBox(width: w, height: h ?? (_shown == null ? w * 3 / 4 : null), child: child);
    Widget picture(ImageProvider inner) => Image(
          key: widget.imageKey,
          image: CoverImage(inner, width: (w * dpr).round(), height: ((h ?? 0) * dpr).round()),
          width: w,
          height: h,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
          errorBuilder: (context, e, _) {
            debugPrint('photo: did not decode: $e');
            return box(widget.placeholder(context, false));
          },
        );
    if (_engine) return picture(FileImage(File(widget.path!)));
    final future = _future;
    if (future == null) return box(widget.placeholder(context, false));
    final f = widget.f;
    return FutureBuilder<Uint8List?>(
      future: future,
      initialData: f == null ? null : cachedImageBytes(f.id),
      builder: (context, s) {
        final done = s.connectionState == ConnectionState.done;
        final bytes = s.data ?? (done ? null : _shown);
        if (bytes == null) {
          if (done && f != null && imagePreviewReady(f) && widget.onNone != null) {
            return box(widget.onNone!(context));
          }
          return box(widget.placeholder(context, !done));
        }
        _shown = bytes;
        return picture(MemoryImage(bytes));
      },
    );
  }
}

/// The side (physical pixels) a thumbnail of [w] × [h] points is decoded at by the OS, in steps of 256 so that a tile
/// that grows or shrinks a little reuses its copy.
int _decodeSide(BuildContext context, double w, double? h) {
  final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2;
  final side = math.max(w, h ?? 0) * dpr;
  return math.max(1, (side / 256).ceil()) * 256;
}

int _bytesOf(String path, int? known) {
  if (known != null) return known;
  try {
    return File(path).lengthSync();
  } on FileSystemException {
    return 0;
  }
}

/// The OS's small copies of the owner's own photos (path and side → the job): the composer's square, a Send's tile and
/// an album row ask once each; the oldest go beyond a Send's worth.
final _osThumbs = <String, Future<Uint8List?>>{};

Future<Uint8List?> _osThumb(MediaShow os, String path, int px) {
  final key = '$px:$path';
  final job = _osThumbs.remove(key);
  if (job != null) return _osThumbs[key] = job;
  if (_osThumbs.length > 90) _osThumbs.remove(_osThumbs.keys.first);
  return _osThumbs[key] = () async {
    try {
      return (await os.photo(path, maxPixels: px)).bytes;
    } on MediaShowException catch (e) {
      debugPrint('photo: the OS could not show it: $e');
      return null;
    }
  }();
}

/// The bytes of the owner's own photo at [path] for the viewer: a picture's file as it is (the viewer decodes it at the
/// screen's size), a camera photo or a picture too large to read whole as the OS's larger display copy; `null` when
/// there is none here (no OS decoders for a camera photo, a file that is gone).
Future<Uint8List?> loadOwnPhotoBytes(String path, {MediaClass? media}) async {
  final kind = media ?? mediaClassOfPath(path);
  final os = MediaShow.instance;
  if (kind == MediaClass.picture && (os == null || _bytesOf(path, null) <= ownPictureEngineLimit)) {
    try {
      return await File(path).readAsBytes();
    } on FileSystemException {
      return null;
    }
  }
  if (!kind.isPhoto || os == null) return null;
  try {
    return (await os.photo(path, maxPixels: cameraPhotoFull)).bytes;
  } on MediaShowException catch (e) {
    debugPrint('photo: the OS could not show it: $e');
    return null;
  }
}

/// The viewer's picture of the owner's own photo at [path] (the composer, Note to Self).
ViewerImage ownPhotoViewerImage(
        {required String id, required String name, required String path, MediaClass? media, int? size, String? savedPath}) =>
    ViewerImage(
      id: id,
      name: name,
      size: size,
      savedPath: savedPath,
      ownPath: path,
      load: (_) => loadOwnPhotoBytes(path, media: media),
    );

/// The viewer strip's thumbnail of [v], [side] points square: the same thumbnail as in the chat, on the viewer's dark.
class ViewerStripThumb extends StatelessWidget {
  const ViewerStripThumb(this.v, {super.key, required this.side});
  final ViewerImage v;
  final double side;

  static Widget _dark(BuildContext context, bool loading) =>
      const Center(child: Icon(Icons.image_outlined, size: 18, color: Colors.white54));

  @override
  Widget build(BuildContext context) {
    final f = v.file;
    final own = v.ownPath;
    if (f != null) {
      return PhotoThumb.chat(f, width: side, height: side, placeholder: _dark, onNone: (c) => _dark(c, false));
    }
    if (own != null) return PhotoThumb.file(own, width: side, height: side, placeholder: _dark);
    final b = cachedImageBytes(v.id);
    if (b == null) return _dark(context, false);
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2;
    final px = (side * dpr).round();
    return Image(image: CoverImage(MemoryImage(b), width: px, height: px), fit: BoxFit.cover, gaplessPlayback: true);
  }
}

/// The cache key of a [CoverImage]: its inner picture's key and the size it covers.
@immutable
final class CoverImageKey {
  const CoverImageKey(this.inner, this.width, this.height);
  final Object inner;
  final int width;
  final int height;

  @override
  bool operator ==(Object other) =>
      other is CoverImageKey && other.inner == inner && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(inner, width, height);
}

/// [inner] decoded so that it covers [width] × [height] physical pixels (the shorter side fills the box; a [height] of
/// 0: [width] alone), at the photo's own aspect, never enlarged. Like [ResizeImage], which can only fit inside a box
/// or force one side: a cover crop needs the side that is shorter relative to the box, known only once the header is
/// read ([ui.TargetImageSizeCallback]).
class CoverImage extends ImageProvider<CoverImageKey> {
  const CoverImage(this.inner, {required this.width, required this.height});
  final ImageProvider inner;
  final int width;
  final int height;

  @override
  Future<CoverImageKey> obtainKey(ImageConfiguration configuration) {
    // Synchronous when the inner key is (as ResizeImage does): a picture already in the cache shows in this frame
    Completer<CoverImageKey>? completer;
    SynchronousFuture<CoverImageKey>? result;
    unawaited(inner.obtainKey(configuration).then((Object key) {
      final k = CoverImageKey(key, width, height);
      if (completer == null) {
        result = SynchronousFuture<CoverImageKey>(k);
      } else {
        completer.complete(k);
      }
    }));
    final now = result;
    if (now != null) return now;
    completer = Completer<CoverImageKey>();
    return completer.future;
  }

  @override
  ImageStreamCompleter loadImage(CoverImageKey key, ImageDecoderCallback decode) {
    Future<ui.Codec> sized(ui.ImmutableBuffer buffer, {ui.TargetImageSizeCallback? getTargetSize}) =>
        decode(buffer, getTargetSize: (w, h) {
          if (w <= 0 || h <= 0 || width <= 0) return ui.TargetImageSize();
          final scale = math.max(width / w, height / h);
          if (scale >= 1) return ui.TargetImageSize();
          return ui.TargetImageSize(width: math.max(1, (w * scale).ceil()));
        });
    return inner.loadImage(key.inner, sized);
  }
}
