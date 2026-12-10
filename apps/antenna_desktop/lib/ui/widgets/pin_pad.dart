// SPDX-License-Identifier: AGPL-3.0-only
// The PIN pad (D-170): dots for the digits typed, a phone keypad, and one button under it. A PIN is 4 to 6 digits:
// the button is enabled from the fourth digit and nothing moves on by itself (the person decides when the PIN is
// complete); a seventh digit is not taken. A hardware keyboard types too (digits, Backspace, Enter). The digits live
// only in the [PinController] of the screen that shows the pad, which clears it after each use.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../theme/x_theme.dart';

/// The fewest and the most digits of a PIN (`antenna_proto::control::pins`).
const pinMin = 4;
const pinMax = 6;

/// The digits typed so far.
class PinController extends ValueNotifier<String> {
  PinController() : super('');

  /// A PIN can be sent: 4 to 6 digits.
  bool get complete => value.length >= pinMin;

  void add(String digit) {
    if (value.length < pinMax) value = value + digit;
  }

  void back() {
    if (value.isNotEmpty) value = value.substring(0, value.length - 1);
  }

  void clear() => value = '';
}

class PinPad extends StatefulWidget {
  const PinPad({
    super.key,
    required this.controller,
    required this.buttonLabel,
    required this.onSubmit,
    this.busy = false,
    this.enabled = true,
    this.corner,
  });

  final PinController controller;

  /// The button under the keypad ("Next", "Open").
  final String buttonLabel;

  /// The button was pressed (or Enter) with 4 to 6 digits.
  final ValueChanged<String> onSubmit;
  final bool busy;

  /// `false` while the core makes the PIN wait.
  final bool enabled;

  /// The keypad's bottom-left key (Face ID), or nothing.
  final Widget? corner;

  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  bool get _active => widget.enabled && !widget.busy;

  void _submit() {
    if (_active && widget.controller.complete) widget.onSubmit(widget.controller.value);
  }

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (!_active) return KeyEventResult.ignored;
    final ch = e.character;
    if (ch != null && RegExp(r'^[0-9]$').hasMatch(ch)) {
      widget.controller.add(ch);
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.backspace) {
      widget.controller.back();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter) {
      _submit();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: _key,
      child: ValueListenableBuilder<String>(
        valueListenable: widget.controller,
        builder: (context, digits, _) => Column(mainAxisSize: MainAxisSize.min, children: [
          _Dots(digits.length),
          const SizedBox(height: XSpace.l),
          for (final row in const [
            ['1', '2', '3'],
            ['4', '5', '6'],
            ['7', '8', '9'],
          ])
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              for (final d in row) _Key(d, size: _Key.sizeFor(context), onTap: _active ? () => widget.controller.add(d) : null),
            ]),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            SizedBox(
                width: _Key.sizeFor(context) + 2 * _Key.gap,
                height: _Key.sizeFor(context),
                child: Center(child: widget.corner)),
            _Key('0', size: _Key.sizeFor(context), onTap: _active ? () => widget.controller.add('0') : null),
            Padding(
              padding: const EdgeInsets.all(_Key.gap),
              child: SizedBox(
                width: _Key.sizeFor(context),
                height: _Key.sizeFor(context),
                child: IconButton(
                  key: const Key('pin-backspace'),
                  tooltip: l.pinDelete,
                  onPressed: _active && digits.isNotEmpty ? widget.controller.back : null,
                  icon: const Icon(Icons.backspace_outlined, size: 22),
                ),
              ),
            ),
          ]),
          const SizedBox(height: XSpace.m),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('pin-next'),
              onPressed: _active && digits.length >= pinMin ? _submit : null,
              child: widget.busy
                  ? SizedBox(
                      width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 1.8, color: XColors.onAccent))
                  : Text(widget.buttonLabel),
            ),
          ),
        ]),
      ),
    );
  }
}

/// Six places; the typed ones filled. The first four are drawn stronger: that many are needed.
class _Dots extends StatelessWidget {
  const _Dots(this.count);
  final int count;

  @override
  Widget build(BuildContext context) => Row(
        key: const Key('pin-dots'),
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < pinMax; i++)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: XSpace.s),
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: i < count ? XColors.accent : Colors.transparent,
                border: Border.all(color: i < count ? XColors.accent : (i < pinMin ? XColors.textDim : XColors.line), width: 1.5),
              ),
            ),
        ],
      );
}

class _Key extends StatelessWidget {
  const _Key(this.digit, {required this.size, this.onTap});
  final String digit;
  final double size;
  final VoidCallback? onTap;

  /// As large as the lock screen's keys; a little smaller on a short screen (an iPhone SE, iPhone Duo's outer
  /// screen), as the lock screen's are there.
  static double sizeFor(BuildContext context) => MediaQuery.sizeOf(context).height >= 740 ? 78 : 68;
  static const gap = 6.0;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(gap),
        child: SizedBox(
          width: size,
          height: size,
          child: Material(
            color: XColors.bg2,
            shape: const CircleBorder(),
            child: InkWell(
              key: Key('pin-key-$digit'),
              customBorder: const CircleBorder(),
              onTap: onTap,
              child: Center(child: Text(digit, style: XText.h1.copyWith(fontWeight: FontWeight.w400))),
            ),
          ),
        ),
      );
}
