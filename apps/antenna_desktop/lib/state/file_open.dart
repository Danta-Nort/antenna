// SPDX-License-Identifier: AGPL-3.0-only
// The one gate between a file in a chat and the phone's Quick Look (D-165 as built, D-220). Quick Look gets only the
// daemon's saved copy of a received file, and only when the same rule that lets a photo reach the OS's decoders lets
// it through: saved on this device, from a contact at trust level 3 or above or a person kept Normal, Close or Family,
// passed by the check (`clean`, or on a phone a person's file it could not check at all, saved unopened: the only
// finding `sandbox_unavailable`), and nothing that says the container was not parsed whole. Never a file still offered,
// downloading, being checked, waiting for the owner, held, a threat or suspicious, or one whose check failed for any
// other reason. The owner's own sent file is theirs: the copy this device kept of it. Pure functions: no I/O beyond
// what `localFileOf` checks, no Flutter.

import '../protocol/x_control.dart';
import 'camera_media.dart' show mediaUnverifiedLabels, personMediaFrom;

/// Whether a file may go to Quick Look, and if not, why. Every condition must hold; the order only picks the reason a
/// test reads.
enum QuickLookGate {
  /// Quick Look may show it.
  open,

  /// No saved copy here: offered, downloading, being checked, waiting for the owner, refused, or deleted since.
  notSaved,

  /// The contact is below level 3 and not a person kept close enough: nothing of theirs reaches the OS's viewers.
  lowLevel,

  /// The check did not pass it: a threat, suspicious, failed, or not checked at all.
  notClean,

  /// The check found the container broken or could not parse it whole.
  unverified,
}

/// The only finding of a person's file a phone saved without opening it (D-165 as built, 2026-12-02).
const unopenedFinding = 'sandbox_unavailable';

/// The check passed [f]: `clean`, or a phone's unopened file whose only finding is that it could not be checked here.
bool _passed(FileInfo f) {
  if (f.verdict == 'clean') return true;
  return f.verdict == 'failed' && f.findings.isNotEmpty && f.findings.every((x) => x.code == unopenedFinding);
}

/// The gate for file [f] (sent or received) from a contact at trust [level] kept at [closeness]; [saved]: the copy
/// Quick Look would get exists on this device.
QuickLookGate quickLookGateOf(FileInfo f, {required int level, String? closeness, required bool saved}) {
  if (!saved) return QuickLookGate.notSaved;
  // The owner's own file: nothing of a contact's to keep away from the viewer
  if (!f.incoming) return QuickLookGate.open;
  if (f.state != 'accepted' || f.awaitingDecision) return QuickLookGate.notSaved;
  if (level < 3 && !personMediaFrom(level, closeness)) return QuickLookGate.lowLevel;
  if (!_passed(f)) return QuickLookGate.notClean;
  if (f.labels.any(mediaUnverifiedLabels.contains) || f.findings.any((x) => mediaUnverifiedLabels.contains(x.code))) {
    return QuickLookGate.unverified;
  }
  return QuickLookGate.open;
}
