// SPDX-License-Identifier: AGPL-3.0-only
// Showing camera photos and videos with the OS's own decoders (D-165): ImageIO and AVFoundation, on the iPhone and the
// Mac, over the `antenna/media` channel (ios/Runner/MediaShow.swift, shared by the Mac's Runner). The window never
// decodes HEIC or HEVC itself and bundles no decoder (FAMILY §4, "Follow-up, not built"): where the OS has none
// (Linux, Windows) [MediaShow.instance] is `null` and the conversation says the format cannot be shown here yet.
//
// - `photo` / `video`: a display copy of the original, at most `max` pixels on its longer side, the orientation
//   applied, in sRGB, as JPEG bytes (a video's first frame as its poster), with the original's shown size, a video's
//   length and whether it is HDR. Only pixels come back; the original is never changed.
// - `play`: the system's full-screen player over the app (AVPlayerViewController on the iPhone, AVPlayerView in its
//   own window on the Mac): HDR shown as HDR where the screen can, with its controls, muted under UI tests.
// - `compatible`: a compatible copy in a temporary folder of its own: JPEG for a photo (full size, metadata kept),
//   MP4 with H.264 and AAC for a video, tone-mapped to SDR (BT.709). The caller deletes it with [MediaShow.discard].
// - `saveToPhotos` (iPhone): the original into the photo library, add-only access (HEIC and HDR kept as they are).
// - `share` (iPhone): the system's share sheet with the file.
// - `preview` (iPhone): Quick Look over a saved file, the system's own sandboxed viewer; the app never parses the file.
//   With `edit`, a PDF or a picture offers Apple's Markup (annotate, sign with the saved signatures) on a copy: the
//   original is never changed, and the edited copy comes back in a temporary folder of its own (D-220).
// - `thumbnail` (D-226; iPhone and Mac): a contact's camera photo or video as Quick Look's thumbnail service draws it,
//   decoded in the system's own sandboxed extension process, never in the app's ([OsThumbnails]). Only its pixels come
//   back, at most `max` pixels on the longer side; the size is the thumbnail's.
// - `playStream` (D-166): the same player over a contact's video that has not fully arrived. The player's asset has a
//   URL of its own scheme (`antenna-stream://`); its resource loader asks this side for byte ranges (`readRange
//   {stream, offset, len}`), which come only from the daemon's `file_range`: verified, decrypted bytes, after the
//   video's index passed the daemon's check. Nothing of the file is written to disk for the player.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../state/camera_media.dart';

/// Pixels of a camera file for the screen.
final class MediaRender {
  const MediaRender({required this.bytes, required this.width, required this.height, this.durationMs, this.hdr = false});

  /// JPEG, sRGB, at most the asked size.
  final Uint8List bytes;

  /// The original's size as it is shown (the orientation applied).
  final int width;
  final int height;

  /// A video's length.
  final int? durationMs;

  /// The original is HDR (a gain map, HLG or PQ).
  final bool hdr;
}

/// Why the OS could not do it.
enum MediaShowFailure {
  /// This device has no decoder for it.
  unsupported,

  /// The file could not be read or decoded.
  unreadable,

  /// The compatible copy could not be made.
  convert,

  /// The owner did not allow adding to Photos.
  photosDenied,
}

final class MediaShowException implements Exception {
  const MediaShowException(this.reason, [this.message = '']);
  final MediaShowFailure reason;
  final String message;

  @override
  String toString() => 'media: ${reason.name}${message.isEmpty ? '' : ': $message'}';
}

/// What Quick Look did with a file (D-220).
@immutable
final class QuickLookOutcome {
  const QuickLookOutcome({required this.shown, this.editedCopy});

  /// Quick Look cannot show it (or there is none here): the caller offers the share sheet.
  static const notShown = QuickLookOutcome(shown: false);

  /// Shown, and closed without an edited copy.
  static const closed = QuickLookOutcome(shown: true);

  final bool shown;

  /// The copy the person marked up and saved (Markup's Done), or `null`.
  final String? editedCopy;
}

/// The OS's decoders, player and sharing for camera photos and videos.
abstract interface class MediaShow {
  Future<MediaRender> photo(String path, {required int maxPixels});

  Future<MediaRender> video(String path, {required int maxPixels});

  /// The system's full-screen player for the video at [path], [title] its name.
  Future<void> play(String path, {required String title});

  /// The same player over a video of [size] bytes and type [mime] that is still arriving (D-166): every byte it asks
  /// for comes from [read] (the daemon's `file_range`), and nothing else.
  Future<void> playStream(
      {required String id,
      required int size,
      required String mime,
      required String title,
      required Future<Uint8List> Function(int offset, int len) read});

  /// A compatible copy of [path] (JPEG or MP4), in a temporary folder of its own.
  Future<String> compatibleCopy(String path);

  /// Deletes a copy [compatibleCopy] made.
  Future<void> discard(String copy);

  /// The device has a photo library the app may add to (the iPhone).
  bool get canSaveToPhotos;

  /// The device has a share sheet (the iPhone).
  bool get canShare;

  Future<void> saveToPhotos(String path);

  /// `false` when the person closed the sheet without sharing.
  Future<bool> share(String path);

  /// Quick Look over [path] (the iPhone), answered once the viewer is closed: not shown when it cannot show this type,
  /// or on a device without it. With [edit], a PDF or a picture offers Markup on a copy, and the outcome carries the
  /// copy the person saved ([QuickLookOutcome.editedCopy], in a temporary folder of its own; the caller takes it over
  /// or deletes it with [discard]).
  Future<QuickLookOutcome> preview(String path, {bool edit = false});

  /// This device's (`null`: no decoders here, Linux and Windows).
  static MediaShow? instance;
}

/// Pictures of a contact's camera photos and videos decoded outside the app's process (D-226): the window shows a
/// received HEIC, HEIF, AVIF, QuickTime or MP4 file only through these, so a codec bug a crafted file reaches runs in the
/// system's sandboxed thumbnail process, not next to the unlocked node. `null` where the OS has no such service (Android,
/// Linux, Windows): there a received camera file is decoded as before ([MediaShow]), which D-226 lists as not covered.
abstract interface class OsThumbnails {
  /// A picture of the photo or video at [path], at most [maxPixels] on its longer side; its width and height are the
  /// picture's own.
  Future<MediaRender> thumbnail(String path, {required int maxPixels});

  /// This device's (`null`: no out-of-process thumbnails here).
  static OsThumbnails? instance;
}

final class ChannelMediaShow implements MediaShow, OsThumbnails {
  const ChannelMediaShow({required this.phone});

  /// The iPhone: Photos and the share sheet.
  final bool phone;

  static const _channel = MethodChannel('antenna/media');

  /// The readers of the videos playing as they arrive, by stream token (the player asks with it).
  static final Map<String, Future<Uint8List> Function(int, int)> _streams = {};
  static int _next = 0;

  /// The player's asks for bytes (`readRange {stream, offset, len}`); an unknown stream or a refused range is an
  /// error the player shows as its own.
  static Future<Object?> _onCall(MethodCall call) async {
    if (call.method == 'streamClosed') {
      final args = call.arguments;
      if (args is Map && args['stream'] is String) _streams.remove(args['stream']);
      return null;
    }
    if (call.method != 'readRange') throw MissingPluginException(call.method);
    final args = call.arguments;
    if (args is! Map) throw PlatformException(code: 'bad_args');
    final read = _streams[args['stream']];
    final offset = args['offset'], len = args['len'];
    if (read == null || offset is! int || len is! int || offset < 0 || len <= 0) {
      throw PlatformException(code: 'bad_args', message: 'no such stream or range');
    }
    try {
      return await read(offset, len);
    } on Object catch (e) {
      throw PlatformException(code: 'unreadable', message: '$e');
    }
  }

  static MediaShowException _failure(PlatformException e) => MediaShowException(
      switch (e.code) {
        'unsupported' => MediaShowFailure.unsupported,
        'convert' => MediaShowFailure.convert,
        'photos_denied' => MediaShowFailure.photosDenied,
        _ => MediaShowFailure.unreadable,
      },
      e.message ?? '');

  Future<T?> _call<T>(String method, Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw _failure(e);
    } on MissingPluginException {
      throw const MediaShowException(MediaShowFailure.unsupported);
    }
  }

  Future<MediaRender> _render(String method, String path, int maxPixels) async {
    final r = await _call<Map<Object?, Object?>>(method, {'path': path, 'max': maxPixels});
    final bytes = r?['bytes'];
    final w = r?['width'], h = r?['height'];
    if (bytes is! Uint8List || w is! int || h is! int || w <= 0 || h <= 0) {
      throw const MediaShowException(MediaShowFailure.unreadable, 'no picture');
    }
    final d = r?['durationMs'];
    return MediaRender(bytes: bytes, width: w, height: h, durationMs: d is int ? d : null, hdr: r?['hdr'] == true);
  }

  @override
  Future<MediaRender> photo(String path, {required int maxPixels}) => _render('photo', path, maxPixels);

  @override
  Future<MediaRender> video(String path, {required int maxPixels}) => _render('video', path, maxPixels);

  @override
  Future<MediaRender> thumbnail(String path, {required int maxPixels}) => _render('thumbnail', path, maxPixels);

  @override
  Future<void> play(String path, {required String title}) => _call<void>('play', {'path': path, 'title': title});

  @override
  Future<void> playStream(
      {required String id,
      required int size,
      required String mime,
      required String title,
      required Future<Uint8List> Function(int offset, int len) read}) async {
    _channel.setMethodCallHandler(_onCall);
    final stream = '${id.substring(0, id.length < 8 ? id.length : 8)}-${_next++}';
    _streams[stream] = read;
    try {
      await _call<void>(
          'playStream', {'stream': stream, 'size': size, 'mime': mime, 'title': title});
    } on Object {
      _streams.remove(stream);
      rethrow;
    }
  }

  @override
  Future<String> compatibleCopy(String path) async {
    final out = await _call<String>('compatible', {'path': path});
    if (out == null) throw const MediaShowException(MediaShowFailure.convert, 'no copy');
    return out;
  }

  /// The copy and its folder (`antenna-compatible/<random>/<name>`, or a Markup copy's `antenna-edited/<random>/<name>`);
  /// nothing outside such a folder is touched.
  @override
  Future<void> discard(String copy) async {
    final dir = File(copy).parent;
    if (!copyFolders.contains(dir.parent.path.split('/').last)) return;
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Already gone; the system clears the temporary folder too.
    }
  }

  @override
  bool get canSaveToPhotos => phone;

  @override
  bool get canShare => phone;

  @override
  Future<void> saveToPhotos(String path) => _call<void>('saveToPhotos', {'path': path});

  @override
  Future<bool> share(String path) async => await _call<bool>('share', {'path': path}) ?? false;

  /// The folders the native side makes its copies in, each copy in a folder of its own: what [discard] may delete.
  static const copyFolders = {'antenna-compatible', 'antenna-edited'};

  /// The native side answers when the viewer closes: `false` (cannot show it), `true` (shown), or the path of the copy
  /// Markup saved. An app built before `preview` answers "not implemented": not shown, and the caller shares instead.
  @override
  Future<QuickLookOutcome> preview(String path, {bool edit = false}) async {
    if (!phone) return QuickLookOutcome.notShown;
    final Object? r;
    try {
      r = await _call<Object>('preview', {'path': path, 'edit': edit});
    } on MediaShowException {
      return QuickLookOutcome.notShown;
    }
    if (r is String && r.isNotEmpty) return QuickLookOutcome(shown: true, editedCopy: r);
    return r == true ? QuickLookOutcome.closed : QuickLookOutcome.notShown;
  }
}

/// The largest poster the contact takes (`antenna_proto::media::MAX_POSTER`, PROTOCOL §27).
const maxPosterBytes = 32 * 1024;

/// What a camera photo or video the owner is sending looks like, for the contact's placeholder (D-165): its shown
/// size, a video's length and a poster of at most [maxPosterBytes] (320 px, smaller if it does not fit). `null` for any
/// other file, where the OS has no decoder, or when it cannot be read.
Future<MediaRender?> describeCameraFile(String path) async {
  final show = MediaShow.instance;
  final kind = cameraMediaOfPath(path);
  if (show == null || kind == null) return null;
  MediaRender? last;
  for (final side in const [320, 240, 160]) {
    try {
      final r = kind == CameraMedia.photo
          ? await show.photo(path, maxPixels: side)
          : await show.video(path, maxPixels: side);
      if (r.bytes.length <= maxPosterBytes) return r;
      last = r;
    } on MediaShowException catch (e) {
      debugPrint('media: no poster: $e');
      return null;
    }
  }
  // Still too large: the size and the length go without a poster.
  return last == null
      ? null
      : MediaRender(bytes: Uint8List(0), width: last.width, height: last.height, durationMs: last.durationMs);
}
