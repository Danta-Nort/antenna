// SPDX-License-Identifier: AGPL-3.0-only
// The keyboard goes away the way it does in every iOS app (D-170): when the screen or dialog that had the field closes,
// on a tap outside any field, and on a drag of a list. 2026-12-01: after the Profile dialog closed, the keyboard stayed
// up over Settings with no field focused and nothing could close it.

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Drops the focus and hides the system keyboard (also one left up without a focused field).
void releaseKeyboard() {
  FocusManager.instance.primaryFocus?.unfocus();
  SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
}

/// A route that closes (a dialog, a sheet, a page) takes its keyboard with it; a new route starts without the old
/// field's focus (its own autofocus field, if any, takes the focus after it is built).
class KeyboardRouteObserver extends NavigatorObserver {
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => releaseKeyboard();

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) => releaseKeyboard();

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) FocusManager.instance.primaryFocus?.unfocus();
  }
}

/// Around the whole app: a tap that no field or button takes, and the start of a drag of any scroll view, close the
/// keyboard. Taps on fields and buttons win their gesture first, so they are not affected.
class KeyboardRelease extends StatelessWidget {
  const KeyboardRelease({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => NotificationListener<ScrollStartNotification>(
        onNotification: (n) {
          // Only a finger's drag: a list that scrolls by itself (a new message) leaves the keyboard alone
          if (n.dragDetails != null) releaseKeyboard();
          return false;
        },
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: releaseKeyboard,
          child: child,
        ),
      );
}
