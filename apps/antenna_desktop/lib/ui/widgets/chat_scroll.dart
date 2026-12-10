// SPDX-License-Identifier: AGPL-3.0-only
// A conversation's timeline on the phone: a drag of the messages closes the keyboard, as in Messages, Signal and
// Telegram, even when the messages do not fill the screen. Flutter's `ScrollViewKeyboardDismissBehavior.onDrag` acts
// only when the list actually moves, so a short chat at its end (an overscroll, no movement on Android's physics)
// kept the keyboard: the listener here takes any drag of the list. A computer keeps its composer focused while the
// owner scrolls with a trackpad.

import 'package:flutter/widgets.dart';

/// The list takes a drag on the phone even when it is shorter than the screen (a new chat); `null` keeps the
/// platform's own physics on a computer.
ScrollPhysics? chatPhysics({required bool phone}) => phone ? const AlwaysScrollableScrollPhysics() : null;

/// On the phone, a drag of [child] (a conversation's list) closes the keyboard.
class ChatKeyboardDismiss extends StatelessWidget {
  const ChatKeyboardDismiss({super.key, required this.phone, required this.child});
  final bool phone;
  final Widget child;

  bool _onScroll(ScrollNotification n) {
    final dragged = switch (n) {
      ScrollStartNotification(:final dragDetails) => dragDetails != null,
      ScrollUpdateNotification(:final dragDetails) => dragDetails != null,
      OverscrollNotification(:final dragDetails) => dragDetails != null,
      _ => false,
    };
    if (dragged) FocusManager.instance.primaryFocus?.unfocus();
    return false;
  }

  @override
  Widget build(BuildContext context) =>
      phone ? NotificationListener<ScrollNotification>(onNotification: _onScroll, child: child) : child;
}
