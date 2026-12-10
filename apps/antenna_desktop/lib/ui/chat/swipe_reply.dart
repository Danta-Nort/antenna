// SPDX-License-Identifier: AGPL-3.0-only
// Swipe a message to the right to answer it (T-30), as in Signal, WhatsApp and Telegram: the message follows the
// finger, a reply arrow shows behind it, a light tap of the haptics says the threshold is passed, and letting go past
// it puts the quote in the composer. The framework's own drag recognizer does the work (a horizontal drag; the chat's
// list keeps vertical moves, the gesture arena decides which by the direction the finger moves first) and an
// animation brings the message back: no gesture engine of our own (CHECKLIST "Gestures").

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../theme/x_theme.dart';

/// How far the message must go before letting go replies.
const swipeReplyThreshold = 56.0;

/// The farthest the message follows the finger.
const _maxShift = 88.0;

class SwipeToReply extends StatefulWidget {
  const SwipeToReply({super.key, required this.onReply, required this.child});
  final VoidCallback onReply;
  final Widget child;

  @override
  State<SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<SwipeToReply> with SingleTickerProviderStateMixin {
  late final AnimationController _back = AnimationController(vsync: this, duration: const Duration(milliseconds: 180))
    ..addListener(() => setState(() => _dx = _from * (1 - Curves.easeOut.transform(_back.value))));
  double _dx = 0;
  double _from = 0;
  bool _armed = false;

  @override
  void dispose() {
    _back.dispose();
    super.dispose();
  }

  void _update(DragUpdateDetails d) {
    if (_back.isAnimating) _back.stop();
    // Only to the right; a little resistance past the threshold
    final next = (_dx + d.delta.dx).clamp(0.0, _maxShift);
    final armed = next >= swipeReplyThreshold;
    if (armed && !_armed) HapticFeedback.lightImpact();
    setState(() {
      _dx = next;
      _armed = armed;
    });
  }

  void _end([DragEndDetails? _]) {
    if (_armed) widget.onReply();
    _armed = false;
    _from = _dx;
    _back.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final shown = (_dx / swipeReplyThreshold).clamp(0.0, 1.0);
    return GestureDetector(
      key: const Key('swipe-reply'),
      behavior: HitTestBehavior.translucent,
      dragStartBehavior: DragStartBehavior.down,
      supportedDevices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus},
      onHorizontalDragUpdate: _update,
      onHorizontalDragEnd: _end,
      onHorizontalDragCancel: _end,
      // passthrough: the message keeps the row's full width. A loose Stack shrank it to its words and put it at the
      // start, so on the phone every message, mine too, stood on the left (the owner's report on 264330000).
      child: Stack(clipBehavior: Clip.none, fit: StackFit.passthrough, children: [
        if (_dx > 0)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            child: Center(
              child: Opacity(
                opacity: shown,
                child: Transform.scale(
                  scale: 0.6 + 0.4 * shown,
                  child: Container(
                    key: const Key('swipe-reply-arrow'),
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(color: _armed ? XColors.accentSoft : XColors.bg2, shape: BoxShape.circle),
                    child: Icon(Icons.reply_rounded,
                        size: 18, color: _armed ? XColors.accent : XColors.textDim, semanticLabel: context.l.msgSwipeReply),
                  ),
                ),
              ),
            ),
          ),
        Transform.translate(offset: Offset(_dx, 0), child: widget.child),
      ]),
    );
  }
}
