// SPDX-License-Identifier: AGPL-3.0-only
// The call screen's controls (D-157) as WhatsApp lays them out: one compact bar at the very bottom, clear of the face,
// always there unless the person hides it; icons only (each with its name for VoiceOver), a filled button for a
// setting that is on, and the red End in the same row and size family. The bar is a "Liquid Glass" capsule like the
// system bars of iOS 26: the picture behind it blurred, a translucent tint, a light edge. An incoming call keeps the
// two big Decline and Accept buttons with their words.

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../theme/x_theme.dart';

/// The red of End and Decline.
const callRed = Color(0xFFE5484D);

/// The green of Accept.
const callGreen = Color(0xFF30A46C);

/// One button of the in-call row: a circle with an icon; [selected] fills it white (the setting is on).
class CallButton extends StatelessWidget {
  const CallButton(
      {super.key, required this.icon, required this.label, required this.onTap, this.color, this.selected = false});
  final IconData icon;

  /// What VoiceOver reads; the row shows no words.
  final String label;
  final VoidCallback onTap;
  final Color? color;
  final bool selected;

  static const size = 48.0;

  @override
  Widget build(BuildContext context) {
    final bg = color ?? (selected ? Colors.white : Colors.white.withValues(alpha: 0.14));
    final fg = color != null ? Colors.white : (selected ? Colors.black : Colors.white);
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: bg,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(width: size, height: size, child: Icon(icon, color: fg, size: 24)),
        ),
      ),
    );
  }
}

/// The in-call bar: the buttons side by side in a glass capsule, scaled down rather than wrapped on a narrow screen.
class CallControlRow extends StatelessWidget {
  const CallControlRow({super.key, required this.children});
  final List<Widget> children;

  static const _pad = 8.0;

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(CallButton.size / 2 + _pad);
    return Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: ClipRRect(
          borderRadius: shape,
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
            child: DecoratedBox(
              key: const Key('call-glass'),
              decoration: BoxDecoration(
                borderRadius: shape,
                // A lighter top, as light falls on glass, over a dark tint that keeps white icons readable on any picture
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.white.withValues(alpha: 0.22), Colors.black.withValues(alpha: 0.28)],
                ),
                border: Border.all(color: Colors.white.withValues(alpha: 0.35), width: 0.8),
              ),
              child: Padding(
                padding: const EdgeInsets.all(_pad),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  for (var i = 0; i < children.length; i++) ...[
                    if (i > 0) const SizedBox(width: XSpace.m),
                    children[i],
                  ],
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A big round button with its word under it: Decline and Accept of an incoming call, the report's actions.
class CallBigButton extends StatelessWidget {
  const CallBigButton(
      {super.key, required this.icon, required this.label, required this.onTap, this.color, this.selected = false});
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? color;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final bg = color ?? (selected ? Colors.white : Colors.white.withValues(alpha: 0.18));
    final fg = color != null ? Colors.white : (selected ? Colors.black : Colors.white);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Semantics(
        button: true,
        label: label,
        child: Material(
          color: bg,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox(width: 64, height: 64, child: Icon(icon, color: fg, size: 28)),
          ),
        ),
      ),
      const SizedBox(height: XSpace.s),
      Text(label, style: const TextStyle(color: Colors.white, fontSize: XType.caption)),
    ]);
  }
}
