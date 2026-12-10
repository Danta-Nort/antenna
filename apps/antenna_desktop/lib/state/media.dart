// SPDX-License-Identifier: AGPL-3.0-only
// What a file is and how a chat's files are sorted and grouped for showing them (D-UI-46). This file is the window's
// one media classifier: whether something is a photo, a video, audio or anything else is decided here and only here,
// for every chat (one-to-one, Support, agents' chats, groups, Note to Self) and for both sides of a send, so the same
// photo can never be a picture in one place and a file row in another (T-27, docs/CHECKLIST.md "Media";
// `test/widget/media_classifier_guard_test.dart` fails on a type check anywhere else). By content: a file of the
// owner's by its first bytes ([sniffMedia]), a file in a chat by the type a check found in its bytes (this device's,
// else the sender's); a name only for a file whose bytes nobody has typed. Pure functions: no Flutter, no I/O but the
// first bytes of a path.
//
// What the class decides is how a file looks (a tile in an album, a row). What a tile may show is decided elsewhere and
// is not loosened by it: a received picture only ever from the daemon's safe preview, a received camera photo only
// through the D-165 gate (`camera_media.dart`).

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../protocol/x_control.dart';

/// What a file is, by its content.
enum MediaClass {
  /// A still picture the engine decodes: PNG, JPEG (any extension, `.jfif` too), GIF (its first frame), WebP, BMP,
  /// TIFF.
  picture,

  /// A camera photo in an ISO-BMFF container (HEIC, HEIF, AVIF; a Live Photo's still): the OS decodes it (D-159,
  /// D-165).
  cameraPhoto,

  /// A video.
  video,

  /// Audio (a voice message among them).
  audio,

  /// Text, code, markup, data (an SVG is text: its source is shown, never rendered).
  text,

  /// Anything else.
  other;

  /// A photo of either kind: one tile of an album.
  bool get isPhoto => this == picture || this == cameraPhoto;
}

/// How many first bytes [sniffMedia] needs.
const mediaSniffBytes = 32;

/// The `ftyp` brands of HEIF/AVIF stills and image sequences (ISO/IEC 23008-12, AV1 Image File Format).
const _photoBrands = {'heic', 'heix', 'heim', 'heis', 'hevc', 'hevx', 'mif1', 'msf1', 'avif', 'avis'};

/// The `ftyp` brands of MPEG-4 audio.
const _audioBrands = {'M4A ', 'M4B ', 'M4P '};

/// What the bytes [head] (the first [mediaSniffBytes] of a file) are, by their signature; `null` when no signature
/// matches (text, documents, archives: [MediaClass.other] for a caller that has nothing else to go on).
MediaClass? sniffMedia(List<int> head) {
  bool at(int offset, List<int> magic) {
    if (head.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (head[offset + i] != magic[i]) return false;
    }
    return true;
  }

  if (at(0, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return MediaClass.picture;
  if (at(0, const [0xFF, 0xD8, 0xFF])) return MediaClass.picture;
  if (at(0, const [0x47, 0x49, 0x46, 0x38])) return MediaClass.picture;
  if (at(0, const [0x52, 0x49, 0x46, 0x46]) && at(8, const [0x57, 0x45, 0x42, 0x50])) return MediaClass.picture;
  if (at(0, const [0x49, 0x49, 0x2A, 0x00]) || at(0, const [0x4D, 0x4D, 0x00, 0x2A])) return MediaClass.picture;
  // BMP: "BM", then a reserved pair of zero words at 6..9
  if (at(0, const [0x42, 0x4D]) && at(6, const [0, 0, 0, 0])) return MediaClass.picture;
  // ISO-BMFF: `ftyp` at 4, the major brand at 8; a still's brand may also be among the compatible ones
  if (at(4, const [0x66, 0x74, 0x79, 0x70]) && head.length >= 12) {
    final brands = <String>[
      for (var o = 8; o + 4 <= head.length; o += 4)
        if (o != 12) String.fromCharCodes(head.sublist(o, o + 4)),
    ];
    if (brands.any(_photoBrands.contains)) return MediaClass.cameraPhoto;
    if (_audioBrands.contains(brands.first)) return MediaClass.audio;
    return MediaClass.video;
  }
  // QuickTime without `ftyp` (older .mov): a `moov`, `mdat`, `wide` or `free` atom first
  if (at(4, const [0x6D, 0x6F, 0x6F, 0x76]) ||
      at(4, const [0x6D, 0x64, 0x61, 0x74]) ||
      at(4, const [0x77, 0x69, 0x64, 0x65])) {
    return MediaClass.video;
  }
  return null;
}

/// The first [mediaSniffBytes] of the file at [path], or `null` when it cannot be read.
Uint8List? readMediaHead(String path) {
  RandomAccessFile? f;
  try {
    f = File(path).openSync();
    return f.readSync(mediaSniffBytes);
  } on FileSystemException {
    return null;
  } finally {
    f?.closeSync();
  }
}

/// What the owner's own file at [path] is (a file about to be sent): by its bytes; by its [name] only when it cannot be
/// read at all (its bytes then never reach anyone either).
MediaClass mediaClassOfPath(String path, {String? name}) {
  final head = readMediaHead(path);
  if (head != null && head.isNotEmpty) return sniffMedia(head) ?? MediaClass.other;
  return mediaClassOfName(name ?? path.split('/').last);
}

/// The check's types of camera photos (`antenna_files::media`, by the `ftyp` brand).
const cameraPhotoMimes = {'image/heic', 'image/heif', 'image/avif'};

/// The check's types of camera videos.
const cameraVideoMimes = {'video/quicktime', 'video/mp4'};

/// Text by type, apart from `text/*`: data and markup formats the check reads as text.
const _textMimes = {
  'application/json',
  'application/xml',
  'application/x-yaml',
  'application/yaml',
  'application/toml',
  'application/javascript',
  'application/x-sh',
  'application/sql',
  'image/svg+xml',
};

/// What a type a check found in a file's bytes says; `null` for an empty or generic type (no signature known).
MediaClass? mediaClassOfMime(String? mime) {
  if (mime == null || mime.isEmpty || mime == 'application/octet-stream') return null;
  final m = mime.toLowerCase();
  if (_textMimes.contains(m) || m.startsWith('text/')) return MediaClass.text;
  if (cameraPhotoMimes.contains(m)) return MediaClass.cameraPhoto;
  if (m.startsWith('image/')) return MediaClass.picture;
  if (m.startsWith('video/')) return MediaClass.video;
  if (m.startsWith('audio/')) return MediaClass.audio;
  return MediaClass.other;
}

final _pictureName = RegExp(r'\.(png|jpe?g|jfif|jpe|gif|webp|bmp|tiff?|dng)$', caseSensitive: false);
final _cameraPhotoName = RegExp(r'\.(heic|heif|hif|avif)$', caseSensitive: false);
final _videoName = RegExp(r'\.(mov|qt|mp4|m4v)$', caseSensitive: false);
final _audioName = RegExp(r'\.(m4a|aac|mp3|wav|ogg|opus)$', caseSensitive: false);

/// Text by name, when no type is known yet (before the check).
final _textName = RegExp(
    r'\.(txt|md|markdown|csv|tsv|json|jsonl|ya?ml|toml|xml|html?|css|js|ts|tsx|jsx|dart|rs|py|go|java|kt|swift'
    r'|c|h|cc|cpp|hpp|rb|php|sh|zsh|sql|log|ini|cfg|conf|env|svg)$',
    caseSensitive: false);

/// What a file's [name] alone suggests: only for a file nobody typed by its bytes (an older line in the history, a file
/// of the owner's that cannot be read). Never a reason to decode anything.
MediaClass mediaClassOfName(String name) {
  if (_cameraPhotoName.hasMatch(name)) return MediaClass.cameraPhoto;
  if (_pictureName.hasMatch(name)) return MediaClass.picture;
  if (_videoName.hasMatch(name)) return MediaClass.video;
  if (_audioName.hasMatch(name)) return MediaClass.audio;
  if (_textName.hasMatch(name)) return MediaClass.text;
  return MediaClass.other;
}

/// What file [f] of a chat is: for a file this node sent, what the core's record says ([FileInfo.mediaKind], D-222);
/// then the type this device's check found in its bytes (unless the check failed), then the type the sender's check
/// found, then its name when neither typed it. The class shapes the chat only (an album tile, a row); what a tile may
/// show keeps its own rules (`camera_media.dart`, `image_thumbnail.dart`).
MediaClass mediaClassOf(FileInfo f) {
  switch (f.mediaKind) {
    case 'photo':
      final type = (f.mime ?? f.senderMime).toLowerCase();
      return cameraPhotoMimes.contains(type) ? MediaClass.cameraPhoto : MediaClass.picture;
    case 'video':
      return MediaClass.video;
    case 'voice':
      return MediaClass.audio;
  }
  if (f.fileClass == 'code' || f.fileClass == 'text') return MediaClass.text;
  final own = f.verdict == 'failed' ? null : mediaClassOfMime(f.mime);
  if (own != null) return own;
  final claimed = mediaClassOfMime(f.senderMime);
  if (claimed != null) return claimed;
  return mediaClassOfName(f.name);
}

/// [f] is a photo (either kind): one tile of an album on both sides of a send.
bool isPhotoFile(FileInfo f) => mediaClassOf(f).isPhoto;

/// What a group's or a note's file of type [mime] and [name] is (they carry the type the check found).
MediaClass mediaClassOfTyped(String mime, String name) => mediaClassOfMime(mime) ?? mediaClassOfName(name);

/// A video message (D-213) is at most this long: the recorder stops itself there.
const videoNoteMaxMs = 60000;

/// A video message's name: `circle-<anything>.mp4` (the recorder writes `circle-20261203-174512.mp4`). The name is the
/// convention that marks one, with no new field on the wire (D-213, PROTOCOL §27.4).
final _videoNoteName = RegExp(r'^circle-[^/\\]*\.mp4$', caseSensitive: false);

/// [name] is a video message's name (only half of what makes one: see [isVideoNoteTyped]).
bool isVideoNoteName(String name) => _videoNoteName.hasMatch(name);

/// The name a video message is sent under: `circle-20261203-174512.mp4`.
String videoNoteFileName(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return 'circle-${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}.mp4';
}

/// A file of class [kind] named [name], of shown size [width] × [height] when known (`null` or 0: not known), is a
/// video message (D-213): a video by its content, a video message's name, and square when its size is known. A video
/// that is not square, or a square one under another name, is an ordinary video; an older app shows a circle as an
/// ordinary square video.
bool isVideoNoteTyped(MediaClass kind, String name, {int? width, int? height}) {
  if (kind != MediaClass.video || !isVideoNoteName(name)) return false;
  final w = width ?? 0, h = height ?? 0;
  return w <= 0 || h <= 0 || w == h;
}

/// [f] of a chat (one-to-one, Support, agents' chats, groups) is a video message: [mediaClassOf] says video, its name
/// says circle, and the contact's description (`media/0`), when there is one, says square.
bool isVideoNote(FileInfo f) =>
    isVideoNoteTyped(mediaClassOf(f), f.name, width: f.media?.width, height: f.media?.height);

/// What a file is for the Media and files views and the Files screen's filters.
enum MediaKind {
  /// A picture the window shows from its safe preview (received) or its preview copy (sent).
  image,

  /// Text, code, markup, data: shown as a one-line snippet.
  text,

  /// Anything else: a row with its type icon.
  file,
}

/// The kind of [f] for the Media and files views and the Files screen's filters ([mediaClassOf]).
MediaKind mediaKindOf(FileInfo f) => switch (mediaClassOf(f)) {
      MediaClass.text => MediaKind.text,
      MediaClass.picture || MediaClass.cameraPhoto => MediaKind.image,
      _ => MediaKind.file,
    };

/// The files among [files] whose name holds [query] (ignoring case; empty: all) and of [kind] (`null`: any), newest
/// first.
List<FileInfo> searchFiles(Iterable<FileInfo> files, {String query = '', MediaKind? kind}) {
  final q = query.trim().toLowerCase();
  return [
    for (final f in files)
      if ((kind == null || mediaKindOf(f) == kind) && (q.isEmpty || f.name.toLowerCase().contains(q))) f,
  ]..sort((a, b) => b.createdMs.compareTo(a.createdMs));
}

/// Pictures sent one after another within this time join one album (the window sends an album as one file each).
const albumGap = Duration(minutes: 2);

/// The most pictures in one album: as many as one pick of the system's picker (`MediaPickerMany.limit` on the iPhone,
/// `MEDIA_MANY` on Android, the share extension's `ShareInbox.maxItems`), so one multi-select is one album, in its
/// order (D-228). 100 is WhatsApp's per-send cap and Android's Photo Picker's own most (`getPickImagesMaxLimit`).
/// No wire field carries it: an album is adjacency, so an older window that groups fewer draws several bubbles and
/// loses nothing.
const albumMax = 100;

/// The most tiles an album's bubble draws (D-228): a larger album shows its first [albumShown] in three rows of three,
/// the last with "+N", where N is the photos not drawn at all, as Signal's grid counts them. Every photo is still in the
/// viewer, which any tile opens.
const albumShown = 9;

/// How many of an album of [n] its bubble draws as tiles.
int albumTiles(int n) => n > albumShown ? albumShown : n;

/// [next] continues the album [prev] ends with: both pictures, both sent or both received, close in time.
bool joinsAlbum(FileInfo prev, FileInfo next) =>
    isPhotoFile(prev) &&
    isPhotoFile(next) &&
    prev.direction == next.direction &&
    (next.createdMs - prev.createdMs).abs() <= albumGap.inMilliseconds;

/// A text or a voice message right after photos is their caption (T-29; a voice message since the owner's report of
/// 2026-12-04): the same sender, the same day, the next message, within [albumGap] of the last photo. The send review
/// sends the caption, typed or spoken, as the message after its album, and the chat's bar sends a voice message after
/// the files waiting in it (no wire change, so an older window shows it as the next message); every chat (one-to-one,
/// Support, agents' chats, groups, Note to Self) draws a message that meets this rule under the album, on both sides.
/// Each chat decides only which of its messages is a text or a voice message; the rule is this one.
bool captionFollows({required bool sameSender, required DateTime photoAt, required DateTime textAt}) =>
    sameSender &&
    photoAt.year == textAt.year &&
    photoAt.month == textAt.month &&
    photoAt.day == textAt.day &&
    (textAt.millisecondsSinceEpoch - photoAt.millisecondsSinceEpoch).abs() <= albumGap.inMilliseconds;

/// How an album of [n] pictures is laid out: the number of pictures in each row, top to bottom. One row for two, a
/// wide picture over two for three, then rows of two and three with the fuller rows at the bottom.
List<int> albumRows(int n) {
  if (n <= 0) return const [];
  if (n <= 2) return [n];
  if (n == 3) return const [1, 2];
  if (n == 4) return const [2, 2];
  final threes = n ~/ 3;
  return switch (n % 3) {
    0 => List.filled(threes, 3),
    1 => [2, 2, ...List.filled(threes - 1, 3)],
    _ => [2, ...List.filled(threes, 3)],
  };
}

/// The pixel size from the header of a PNG or a JPEG (the daemon's previews are PNG, the window's preview copies PNG;
/// a JPEG for completeness), without decoding; `null` for anything else.
(int, int)? imageSizeOf(Uint8List b) {
  // PNG: the signature, then IHDR's width and height.
  if (b.length >= 24 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
    final d = ByteData.sublistView(b);
    final w = d.getUint32(16);
    final h = d.getUint32(20);
    return w > 0 && h > 0 ? (w, h) : null;
  }
  // JPEG: walk the markers to the first start of frame.
  if (b.length >= 4 && b[0] == 0xFF && b[1] == 0xD8) {
    var i = 2;
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) return null;
      final marker = b[i + 1];
      if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
        i += 2;
        continue;
      }
      final len = (b[i + 2] << 8) | b[i + 3];
      final sof = marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC;
      if (sof) {
        final h = (b[i + 5] << 8) | b[i + 6];
        final w = (b[i + 7] << 8) | b[i + 8];
        return w > 0 && h > 0 ? (w, h) : null;
      }
      if (len < 2) return null;
      i += 2 + len;
    }
  }
  return null;
}

/// A picture of [size] drawn inline at most [maxW] × [maxH] logical pixels, not enlarged past its own size and not
/// smaller than [minSide] on its shorter side (a thin strip stays tappable): its aspect ratio kept where it fits.
(double, double) inlineSize((int, int)? size, {double maxW = 320, double maxH = 320, double minSide = 96}) {
  if (size == null) return (maxW * 0.75, maxW * 0.56);
  final (w, h) = size;
  final k = math.min(1.0, math.min(maxW / w, maxH / h));
  var dw = w * k;
  var dh = h * k;
  if (dw < minSide && dh < minSide) {
    final up = minSide / math.max(dw, dh);
    dw *= up;
    dh *= up;
  }
  return (dw.clamp(minSide / 2, maxW), dh.clamp(minSide / 2, maxH));
}

/// [path] for a line such as "Saved to ~/Desktop/report.pdf": the home folder as `~`.
String shortPath(String path, {String? home}) {
  if (home != null && home.length > 1 && (path == home || path.startsWith('$home/'))) {
    return '~${path.substring(home.length)}';
  }
  return path;
}

/// The first line of [text] with something in it, trimmed, at most [max] characters: a text file's one-line snippet.
String? snippetOf(String? text, {int max = 140}) {
  if (text == null) return null;
  for (final line in text.split('\n')) {
    final t = line.trim();
    if (t.isNotEmpty) return t.length <= max ? t : '${t.substring(0, max - 1)}…';
  }
  return null;
}
