// SPDX-License-Identifier: AGPL-3.0-only
// A list row's swipe actions, as in Signal and Mail on iOS: a swipe reveals round buttons with labels under the row
// (right: those of [start], left: those of [end]); past the threshold a full swipe performs the first action of that
// side, with a haptic as the threshold is crossed; a tap anywhere else closes the row. One row is open at a time.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/x_theme.dart';

/// One round button under a row.
class SwipeAction {
  const SwipeAction({required this.key, required this.label, required this.icon, required this.color, required this.onTap});
  final Key key;
  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
}

class SwipeActions extends StatefulWidget {
  const SwipeActions({super.key, required this.child, this.start = const [], this.end = const []});
  final Widget child;

  /// Revealed by a swipe to the right (on the left side).
  final List<SwipeAction> start;

  /// Revealed by a swipe to the left (on the right side).
  final List<SwipeAction> end;

  /// The width of one action.
  static const actionWidth = 76.0;

  /// The open row; opening another closes it.
  static final open = ValueNotifier<Object?>(null);

  @override
  State<SwipeActions> createState() => _SwipeActionsState();
}

class _SwipeActionsState extends State<SwipeActions> with SingleTickerProviderStateMixin {
  late final _ctl = AnimationController.unbounded(vsync: this);
  double _width = 0;
  bool _pastFull = false;

  double get _dx => _ctl.value;

  @override
  void initState() {
    super.initState();
    SwipeActions.open.addListener(_otherOpened);
  }

  @override
  void dispose() {
    SwipeActions.open.removeListener(_otherOpened);
    if (SwipeActions.open.value == this) SwipeActions.open.value = null;
    _ctl.dispose();
    super.dispose();
  }

  void _otherOpened() {
    if (SwipeActions.open.value != this && _dx != 0) _animateTo(0);
  }

  double get _fullAt => _width * 0.6;

  void _update(DragUpdateDetails d) {
    var next = _dx + d.delta.dx;
    if (widget.start.isEmpty && next > 0) next = 0;
    if (widget.end.isEmpty && next < 0) next = 0;
    _ctl.value = next.clamp(-_width, _width);
    final past = _dx.abs() >= _fullAt;
    if (past != _pastFull) {
      _pastFull = past;
      if (past) HapticFeedback.mediumImpact();
    }
  }

  void _end(DragEndDetails d) {
    final side = _dx > 0 ? widget.start : widget.end;
    final open = side.length * SwipeActions.actionWidth;
    if (_dx.abs() >= _fullAt && side.isNotEmpty) {
      _pastFull = false;
      _animateTo(0);
      side.first.onTap();
      return;
    }
    _pastFull = false;
    // Past half an action's width the row opens (as Mail and Signal do): no need to drag the whole set out
    if (_dx.abs() > SwipeActions.actionWidth / 2) {
      SwipeActions.open.value = this;
      _animateTo(_dx > 0 ? open : -open);
    } else {
      _animateTo(0);
    }
  }

  void _animateTo(double v) {
    if (v == 0 && SwipeActions.open.value == this) SwipeActions.open.value = null;
    _ctl.animateTo(v, duration: XMotion.fast, curve: Curves.easeOut);
  }

  Widget _buttons(List<SwipeAction> actions) => Row(mainAxisSize: MainAxisSize.min, children: [
        for (final a in actions)
          SizedBox(
            width: SwipeActions.actionWidth,
            child: InkResponse(
              key: a.key,
              onTap: () {
                _animateTo(0);
                a.onTap();
              },
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(color: a.color, shape: BoxShape.circle),
                  child: Icon(a.icon, size: 22, color: Colors.white),
                ),
                const SizedBox(height: 4),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(a.label, maxLines: 1, style: XText.meta.copyWith(color: XColors.text)),
                ),
              ]),
            ),
          ),
      ]);

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        _width = box.maxWidth;
        return GestureDetector(
          onHorizontalDragUpdate: _update,
          onHorizontalDragEnd: _end,
          behavior: HitTestBehavior.translucent,
          child: AnimatedBuilder(
            animation: _ctl,
            builder: (context, child) => Stack(children: [
              if (_dx > 0)
                Positioned.fill(
                    child: Align(
                        alignment: Alignment.centerLeft,
                        child: KeyedSubtree(key: const Key('swipe-start'), child: _buttons(widget.start)))),
              if (_dx < 0)
                Positioned.fill(
                    child: Align(
                        alignment: Alignment.centerRight,
                        child: KeyedSubtree(key: const Key('swipe-end'), child: _buttons(widget.end)))),
              Transform.translate(
                offset: Offset(_dx, 0),
                // An open row: a tap on it closes it instead of opening the chat
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: _dx == 0 ? null : () => _animateTo(0),
                  // Its own Material: the row's ink shows on it, and it covers the buttons until it moves
                  child: Material(color: XColors.bg1, child: IgnorePointer(ignoring: _dx != 0, child: child)),
                ),
              ),
            ]),
            child: widget.child,
          ),
        );
      });
}
