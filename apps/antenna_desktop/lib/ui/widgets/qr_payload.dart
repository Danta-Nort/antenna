// SPDX-License-Identifier: AGPL-3.0-only
// The data of a QR code in segments (ISO/IEC 18004 §7.4.1): a short QR code (PROTOCOL §29.9) is upper case apart from
// its `#`, and the alphanumeric segments hold 5.5 bits a character where bytes take 8, so the code is version 6 at
// level H (41 modules a side) instead of version 8. `QrPayload.fromString` picks one mode for the whole text, so the
// text is split here.

import 'package:qr/qr.dart';

const _alnum = r'0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:';

/// Maximal runs of the alphanumeric set and of everything else.
final _runs = RegExp(r'[0-9A-Z $%*+\-./:]+|[^0-9A-Z $%*+\-./:]+');

/// [text] as QR segments: each run of at least [minRun] characters of the alphanumeric set is an alphanumeric segment,
/// the rest goes as bytes. A shorter run stays in the byte segment around it: leaving bytes and coming back costs
/// two segment headers (25 bits), which a run of 11 alphanumeric characters (27.5 bits saved) pays for.
QrPayload qrPayloadFor(String text, {int minRun = 11}) {
  final runs = <(bool, String)>[];
  for (final m in _runs.allMatches(text)) {
    final s = m[0]!;
    final alnum = _alnum.contains(s[0]) && (s.length >= minRun || s.length == text.length);
    if (!alnum && runs.isNotEmpty && !runs.last.$1) {
      runs.last = (false, runs.last.$2 + s);
    } else {
      runs.add((alnum, s));
    }
  }
  final p = QrPayload();
  for (final (alnum, s) in runs) {
    if (alnum) {
      p.addAlphaNumeric(s);
    } else {
      p.addString(s);
    }
  }
  return p;
}
