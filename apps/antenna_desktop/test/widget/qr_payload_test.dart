// SPDX-License-Identifier: AGPL-3.0-only
// A short QR code (PROTOCOL §29.9) is drawn in three segments and fits version 6 (41 modules) at level H; the whole
// invite link needs version 14 at H. The segments decode to the same text (the qr package writes them as given).

import 'package:antenna_desktop/ui/widgets/qr_payload.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr/qr.dart';

const _short = 'HTTPS://ANTENNA.CONTACT/#LJNFUWS2LJNFUWS2LJNFUWS2LI.YPB4HQ6DYPB4HQ6DYPB4HQ6DYM';
const _full = 'https://antenna.contact/#a4aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.'
    'beaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.aHR0cHM6Ly9ldWMxLTEucmVsYXkubjAuaXJvaC1jYW5hcnkuaXJvaC5saW5rLi8';

int version(String text, QrErrorCorrectLevel level, {int min = 1}) =>
    QrCode(payload: qrPayloadFor(text), errorCorrectLevel: level, minTypeNumber: min).typeNumber;

void main() {
  test('the short code is version 6 at level H, 41 modules a side', () {
    expect(_short.length, 78);
    expect(version(_short, QrErrorCorrectLevel.high), 6);
    expect(QrCode(payload: qrPayloadFor(_short), errorCorrectLevel: QrErrorCorrectLevel.high).moduleCount, 41);
    // In one byte segment (what QrPayload.fromString makes of it) it would be version 8
    expect(QrCode(payload: QrPayload.fromString(_short), errorCorrectLevel: QrErrorCorrectLevel.high).typeNumber, 8);
    // At least version 4, as the brand code asks
    expect(version(_short, QrErrorCorrectLevel.high, min: 4), 6);
  });

  test('the whole link is no worse than before: lower case stays one byte segment', () {
    expect(version(_full, QrErrorCorrectLevel.high),
        QrCode(payload: QrPayload.fromString(_full), errorCorrectLevel: QrErrorCorrectLevel.high).typeNumber);
    expect(version(_full, QrErrorCorrectLevel.high), 14);
  });

  test('short alphanumeric runs stay inside the bytes around them', () {
    expect(version('abc', QrErrorCorrectLevel.low), 1);
    expect(version('ABC', QrErrorCorrectLevel.low), 1);
    expect(version('x://pair#ABCDEFGHIJ.abc', QrErrorCorrectLevel.low),
        QrCode(payload: QrPayload.fromString('x://pair#ABCDEFGHIJ.abc'), errorCorrectLevel: QrErrorCorrectLevel.low)
            .typeNumber);
  });
}
