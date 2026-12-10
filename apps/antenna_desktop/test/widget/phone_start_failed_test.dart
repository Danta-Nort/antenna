// SPDX-License-Identifier: AGPL-3.0-only
// The phone's start failure screen: the reason in words, not an empty screen.

import 'package:antenna_desktop/ui/phone/start_failed.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a start that threw shows what went wrong', (tester) async {
    await tester.pumpWidget(PhoneStartFailed(
        error: ArgumentError('Couldn\'t resolve native function \'antenna_mobile_start\' in \'dynamic library\'')));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't start Antenna"), findsOneWidget);
    expect(find.textContaining('antenna_mobile_start'), findsOneWidget);
  });
}
