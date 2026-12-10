// SPDX-License-Identifier: AGPL-3.0-only
// The phone's tab bar, as Signal's on iOS 27 (the owner, 2026-12-01): a floating glass capsule (blurred, translucent,
// rounded, inset from the screen's edges and the home indicator) with four tabs, an icon over a label each; the
// active tab sits in a lighter pill in the brand accent; Chats carries the unread count. Nothing else.

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../theme/x_theme.dart';

/// One tab: its key, icons and label, and a count shown on it (0: none).
class PhoneTab {
  const PhoneTab({required this.key, required this.icon, required this.activeIcon, required this.label, this.count = 0});
  final Key key;
  final IconData icon;
  final IconData activeIcon;
  final String label;
  final int count;
}

/// Glass: a blurred, translucent fill over whatever scrolls under it, with a hairline edge.
class GlassCapsule extends StatelessWidget {
  const GlassCapsule({super.key, required this.child, this.radius = 32, this.padding = EdgeInsets.zero});
  final Widget child;
  final double radius;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: XColors.bg1.withValues(alpha: XColors.isDark ? 0.72 : 0.78),
              borderRadius: BorderRadius.circular(radius),
              border: Border.all(color: XColors.line),
            ),
            child: Padding(padding: padding, child: child),
          ),
        ),
      );
}

class PhoneTabBar extends StatelessWidget {
  const PhoneTabBar({super.key, required this.tabs, required this.index, required this.onSelect});
  final List<PhoneTab> tabs;
  final int index;
  final ValueChanged<int> onSelect;

  /// The bar's height, without the space under it.
  static const height = 64.0;

  /// What a screen above the bar keeps free at its bottom so nothing hides under the capsule.
  static double reserve(BuildContext context) => height + 8 + MediaQuery.paddingOf(context).bottom.clamp(8, 40);

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, bottom > 0 ? bottom : 12),
      child: GlassCapsule(
        key: const Key('phone-tab-bar'),
        padding: const EdgeInsets.all(4),
        child: SizedBox(
          height: height - 8,
          child: Row(children: [
            for (final (i, t) in tabs.indexed) Expanded(child: _Tab(t, active: i == index, onTap: () => onSelect(i))),
          ]),
        ),
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab(this.t, {required this.active, required this.onTap});
  final PhoneTab t;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = active ? XColors.accent : XColors.textDim;
    return Semantics(
      selected: active,
      button: true,
      label: t.count > 0 ? '${t.label}, ${t.count}' : t.label,
      excludeSemantics: true,
      child: InkWell(
        key: t.key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(28),
        child: AnimatedContainer(
          key: active ? const Key('phone-tab-active') : null,
          duration: XMotion.fast,
          decoration: BoxDecoration(
            color: active ? XColors.accentSoft : Colors.transparent,
            borderRadius: BorderRadius.circular(28),
          ),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Stack(clipBehavior: Clip.none, children: [
              Icon(active ? t.activeIcon : t.icon, size: 24, color: color),
              if (t.count > 0)
                Positioned(
                  right: -12,
                  top: -6,
                  child: Container(
                    key: Key('${(t.key as ValueKey<String>).value}-badge'),
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                    decoration: BoxDecoration(color: XColors.accentFill, borderRadius: BorderRadius.circular(9)),
                    alignment: Alignment.center,
                    child: Text(t.count > 99 ? '99+' : '${t.count}',
                        style: XText.meta.copyWith(color: XColors.onAccent, fontWeight: FontWeight.w600, height: 1.1)),
                  ),
                ),
            ]),
            const SizedBox(height: 2),
            // The capsule's height is fixed: an accessibility text size grows the label up to twice its size, as far
            // as the capsule holds it under the icon (iOS keeps its tab labels fixed; past this they overflowed)
            MediaQuery.withClampedTextScaling(
              maxScaleFactor: 2,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(t.label,
                    maxLines: 1,
                    style: XText.meta.copyWith(color: color, fontWeight: active ? FontWeight.w600 : FontWeight.w500)),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
