// SPDX-License-Identifier: AGPL-3.0-only
// Photos and videos as a phone's camera writes them (D-159: HEIC, HEIF, AVIF photos; QuickTime and MP4 videos, often
// HEVC with 10-bit HDR), and the rule for showing one in the conversation (D-165). The receiving device decodes them
// with the OS's own decoders (ImageIO, AVFoundation; `lib/host/media_show.dart`), so the window hands a received
// original to them only when the rule says so: the file is saved on this device, from a contact at level 3 or above
// or a person the owner keeps Normal, Close or Family (whose photos the node saves by itself, D-165 as built), and its
// check passed whole (`clean`, no `malformed_media` or `media_unverified` label). Anything else keeps the file's row
// or card, as before. Pure functions over the daemon's `FileInfo`: no I/O, no Flutter.

import '../protocol/x_control.dart';
import 'media.dart';

export 'media.dart' show cameraPhotoMimes, cameraVideoMimes;

/// A camera's photo or video.
enum CameraMedia { photo, video }

/// The check's labels that say the container was not parsed whole (D-159): such a file is never decoded here.
const mediaUnverifiedLabels = {'malformed_media', 'media_unverified'};

/// What camera media [f] is, or `null`. A received file only by this device's check (its `mime`): never by the
/// sender's claim or the name. A sent file by the check, the sender's own type, then its name.
CameraMedia? cameraMediaOf(FileInfo f) {
  final mime = f.incoming ? f.mime : (f.mime ?? (f.senderMime.isEmpty ? null : f.senderMime));
  if (mime != null) {
    if (cameraPhotoMimes.contains(mime)) return CameraMedia.photo;
    if (cameraVideoMimes.contains(mime)) return CameraMedia.video;
    return null;
  }
  if (f.incoming) return null;
  return cameraMediaByName(f.name);
}

/// What camera media a file of the owner's is by its [name] (a sent file nobody typed; never a received one).
CameraMedia? cameraMediaByName(String name) => switch (mediaClassOfName(name)) {
      MediaClass.cameraPhoto => CameraMedia.photo,
      MediaClass.video => CameraMedia.video,
      _ => null,
    };

/// What camera media the owner's own file at [path] is, by its bytes (a file about to be sent).
CameraMedia? cameraMediaOfPath(String path) => switch (mediaClassOfPath(path)) {
      MediaClass.cameraPhoto => CameraMedia.photo,
      MediaClass.video => CameraMedia.video,
      _ => null,
    };

/// Whether a received camera file may go to this device's decoders, and if not, why.
enum MediaGate {
  /// Shown inline.
  show,

  /// Not saved on this device yet (downloading, checking, waiting for the owner, or the file is gone).
  notSaved,

  /// The contact is below level 3 and not a person kept close enough ([personMediaFrom]): nothing else from levels
  /// 1–2 is decoded automatically (D-159).
  lowLevel,

  /// The check did not pass it clean.
  notClean,

  /// The container was not parsed whole (`malformed_media`, `media_unverified`).
  unverified,
}

/// The closeness levels of a person whose photos and videos arrive by themselves (D-165, as built 2026-12-01).
const personMediaCloseness = {'normal', 'close', 'family'};

/// A contact at trust [level] that the owner keeps at [closeness] (`null`: a daemon without closeness) is a person
/// whose photos and videos the node saves by itself and the window shows: level 2 or above, Normal, Close or Family.
/// The same rule as the core's (`person_media::from_person`).
bool personMediaFrom(int level, String? closeness) => level >= 2 && personMediaCloseness.contains(closeness);

/// The gate for received camera media [f] from a contact at trust [level] kept at [closeness]; [saved]: the daemon's
/// saved copy exists on this device. Every condition must hold: the order only picks the reason a test or a log reads.
MediaGate mediaGateOf(FileInfo f, {required int level, String? closeness, required bool saved}) {
  if (f.state != 'accepted' || !saved) return MediaGate.notSaved;
  if (level < 3 && !personMediaFrom(level, closeness)) return MediaGate.lowLevel;
  if (f.verdict != 'clean') return MediaGate.notClean;
  if (f.labels.any(mediaUnverifiedLabels.contains) || f.findings.any((x) => mediaUnverifiedLabels.contains(x.code))) {
    return MediaGate.unverified;
  }
  return MediaGate.show;
}

/// The format a compatible copy of [kind] has: JPEG for a photo, MP4 (H.264, AAC, SDR) for a video.
String compatibleFormat(CameraMedia kind) => switch (kind) {
      CameraMedia.photo => 'JPEG',
      CameraMedia.video => 'MP4',
    };

/// The name of [name]'s compatible copy: its stem with `.jpg` or `.mp4`.
String compatibleName(String name, CameraMedia kind) {
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  return '$stem.${kind == CameraMedia.photo ? 'jpg' : 'mp4'}';
}

/// A video's length as a player shows it: `0:07`, `12:34`, `1:02:03`.
String durationLabel(int ms) {
  final s = (ms < 0 ? 0 : ms) ~/ 1000;
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, sec = s % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(sec)}' : '$m:${two(sec)}';
}
