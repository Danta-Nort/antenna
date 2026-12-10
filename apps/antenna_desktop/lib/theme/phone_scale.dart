// SPDX-License-Identifier: AGPL-3.0-only
// The phone's sizes (D-170, the owner 2026-12-01: "buttons and the whole interface bigger"). The window's type scale
// has Body at 14, a computer's size; iOS's Body is 17. Rather than a second scale, the phone reads the same one through
// a text scaler: every size times 17/14, on top of the person's own text size setting (Dynamic Type), so Body is 17 at
// the default setting and grows with it. Primary buttons are 56 tall, the others at least Apple's 44-point target.
// The person may also choose a size of their own in Settings → Text size (D-194): then that size stands in for the
// system's, on the same ×17/14 step.

import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';

/// The system's text scaler with the phone's step on top: Body 14 reads as 17 at the default text size.
@immutable
class PhoneTextScaler extends TextScaler {
  const PhoneTextScaler(this.system, {this._device});

  /// The size under the phone's step: what the system asks for (Dynamic Type, Accessibility sizes), or the size the
  /// person chose in Settings in its place.
  final TextScaler system;

  final TextScaler? _device;

  /// What the system asks for, whatever the person chose (Settings → Text size shows it).
  TextScaler get device => _device ?? system;

  /// iOS's Body over the window's Body.
  static const step = 17 / 14;

  @override
  double scale(double fontSize) => system.scale(fontSize * step);

  @override
  // ignore: deprecated_member_use
  double get textScaleFactor => system.scale(14 * step) / 14;

  @override
  bool operator ==(Object other) => other is PhoneTextScaler && other.system == system && other.device == device;

  @override
  int get hashCode => Object.hash(PhoneTextScaler, system, device);

  @override
  String toString() => 'PhoneTextScaler($system × $step)';
}

/// The primary button's height on the phone.
const phonePrimaryHeight = 56.0;

/// The window's theme with the phone's button heights.
ThemeData phoneTheme(ThemeData base) {
  ButtonStyle? taller(ButtonStyle? s, double h) =>
      s?.copyWith(minimumSize: WidgetStatePropertyAll(Size(64, h)));
  return base.copyWith(
    // The window's compact density takes 8 points off every control: a computer's pointer, not a finger
    visualDensity: VisualDensity.standard,
    filledButtonTheme: FilledButtonThemeData(style: taller(base.filledButtonTheme.style, phonePrimaryHeight)),
    outlinedButtonTheme: OutlinedButtonThemeData(style: taller(base.outlinedButtonTheme.style, 48)),
    textButtonTheme: TextButtonThemeData(style: taller(base.textButtonTheme.style, 44)),
    // iOS pages slide and go back with the swipe from the left edge, on every pushed screen
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
    }),
  );
}

/// [child] with the phone's text sizes (see [PhoneTextScaler]); [size], the person's own size as a factor on Body 17,
/// replaces the system's (`null`: the system's).
Widget withPhoneText(BuildContext context, Widget? child, {double? size}) {
  final mq = MediaQuery.of(context);
  final device = mq.textScaler;
  return MediaQuery(
    data: mq.copyWith(
        textScaler: PhoneTextScaler(size == null ? device : TextScaler.linear(size), device: device)),
    child: child ?? const SizedBox.shrink(),
  );
}
