// SPDX-License-Identifier: AGPL-3.0-only
// The smaller copy of a photo or video (D-159). Photos and videos go in original quality: the bytes the camera wrote,
// with their metadata. Only when the owner chose "Smaller" in Settings, or turned "Original" off in the composer for
// one send, the window sends a copy the platform made instead (the phone: ImageIO JPEG at 2,048 px, AVFoundation HEVC
// at 1080p; ios/Runner/MediaSmaller.swift). Computers have no such copy: they send what the person picked.

import '../state/media.dart';

/// A smaller copy could not be made: nothing was sent, the file waits in the composer.
final class SmallerMediaException implements Exception {
  const SmallerMediaException(this.message);
  final String message;

  @override
  String toString() => 'smaller copy: $message';
}

/// Makes smaller copies of photos and videos (`null` where the platform has none).
abstract interface class SmallerMedia {
  /// A smaller copy of [path] in a temporary folder of its own; throws [SmallerMediaException].
  Future<String> smallerCopy(String path);

  /// Deletes a copy [smallerCopy] made, once it was sent or dropped.
  Future<void> discard(String copy);

  static SmallerMedia? instance;
}

/// Photos and videos a smaller copy can be made of, by their bytes ([mediaClassOfPath], the one classifier): any photo
/// or video but a GIF (an animation would become one frame); not other files.
bool isReducibleMedia(String path) {
  final head = readMediaHead(path);
  final gif = head != null && head.length >= 4 && head[0] == 0x47 && head[1] == 0x49 && head[2] == 0x46;
  final c = mediaClassOfPath(path);
  return !gif && (c.isPhoto || c == MediaClass.video);
}
