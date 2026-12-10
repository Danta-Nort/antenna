// SPDX-License-Identifier: AGPL-3.0-only
// A contact's camera video played before all of it has arrived (D-166, FAMILY §4): the daemon fetches the chunks that
// hold the video's index first and checks it (`file_play`); the system's player then reads verified, decrypted ranges
// from the daemon in the order it asks (`file_range`). The rules are the daemon's (a contact at trust level 3 and above,
// the index parsed); the window offers it only where it could pass, says when the video waits for the rest, and never
// gives the player anything but the daemon's bytes.

import 'package:flutter/foundation.dart';

import '../host/media_show.dart';
import '../protocol/x_control.dart';

/// Where a video's early play stands in the window.
enum EarlyPlayState {
  /// Nothing asked yet: the play button.
  idle,

  /// The daemon is fetching and checking the video's index.
  preparing,

  /// The daemon said this video does not play before it has arrived (its index did not pass, not a video, the
  /// contact's node does not serve ranges, an older daemon): it plays once it has arrived.
  later,

  /// The index did not arrive (the contact is not reachable now): another tap tries again.
  failed,
}

/// The lowest trust level whose videos play before they have arrived (the daemon's `PLAY_MIN_TRUST`).
const earlyPlayMinTrust = 3;

/// Early play of contacts' videos.
mixin EarlyPlayMixin on ChangeNotifier {
  XDaemon get daemon;
  void safeNotify();

  final Map<String, EarlyPlayState> _earlyPlay = {};

  /// Where [fileId]'s early play stands.
  EarlyPlayState earlyPlayOf(String fileId) => _earlyPlay[fileId] ?? EarlyPlayState.idle;

  /// [f] may be offered for playing before it has arrived: a video the contact described (it has a length), from a
  /// contact at trust level 3 and above, still on its way or waiting for the owner, not refused by a check that already
  /// ran, on a device with the OS's player. The daemon decides again on every byte.
  bool earlyPlayable(FileInfo f, int level) {
    if (!f.incoming || MediaShow.instance == null || level < earlyPlayMinTrust) return false;
    // A file that waits for the owner's tap fetches nothing before it (D-174)
    if (f.fetchOnTap) return false;
    if (f.media?.durationMs == null) return false;
    if (!const {'offered', 'downloaded', 'checked'}.contains(f.state)) return false;
    if (f.state == 'checked' &&
        (f.verdict != 'clean' || f.labels.any((c) => c == 'malformed_media' || c == 'media_unverified'))) {
      return false;
    }
    return earlyPlayOf(f.id) != EarlyPlayState.later;
  }

  /// Plays [f] before it has arrived: the daemon's index check, then the system's player over the daemon's ranges.
  Future<void> playEarly(FileInfo f) async {
    final show = MediaShow.instance;
    if (show == null || earlyPlayOf(f.id) == EarlyPlayState.preparing) return;
    _earlyPlay[f.id] = EarlyPlayState.preparing;
    safeNotify();
    EarlyPlayState next;
    try {
      final r = await daemon.filePlay(f.id);
      await show.playStream(
          id: r.id,
          size: r.size,
          mime: r.mime,
          title: f.name,
          read: (offset, len) => daemon.fileRange(r.id, offset: offset, len: len.clamp(1, fileRangeMax)));
      next = EarlyPlayState.idle;
    } on XControlException catch (e) {
      debugPrint('files: ${f.id.substring(0, 8)}: no early play: ${e.code}');
      next = switch (e.code) {
        XErrorCode.network || XErrorCode.timeout => EarlyPlayState.failed,
        _ => EarlyPlayState.later,
      };
    } on MediaShowException catch (e) {
      debugPrint('files: ${f.id.substring(0, 8)}: the player: $e');
      next = EarlyPlayState.later;
    } on Object catch (e) {
      debugPrint('files: ${f.id.substring(0, 8)}: early play: $e');
      next = EarlyPlayState.failed;
    }
    _earlyPlay[f.id] = next;
    safeNotify();
  }
}
