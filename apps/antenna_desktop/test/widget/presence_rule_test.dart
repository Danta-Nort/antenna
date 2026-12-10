// SPDX-License-Identifier: AGPL-3.0-only
// The presence rule the window shows (SPEC §4, PROTOCOL §30.1, D-174): from trust level 3, or Close and Family at any
// level, never Limited or Blocked; the daemon applies the same rule (`closeness::shares_presence`).
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/trust.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('presence comes from trust 3+ or from closeness, never to Limited or Blocked', () {
    for (var level = 1; level <= 5; level++) {
      expect(TrustLevel.presenceAllowed(level, Closeness.close), isTrue, reason: '$level');
      expect(TrustLevel.presenceAllowed(level, Closeness.family), isTrue, reason: '$level');
      expect(TrustLevel.presenceAllowed(level, Closeness.limited), isFalse, reason: '$level');
      expect(TrustLevel.presenceAllowed(level, Closeness.blocked), isFalse, reason: '$level');
      expect(TrustLevel.presenceAllowed(level, Closeness.normal), level >= 3, reason: '$level');
      // A daemon without closeness: the trust rule alone
      expect(TrustLevel.presenceAllowed(level), level >= 3, reason: '$level');
    }
  });
}
