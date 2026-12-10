// SPDX-License-Identifier: AGPL-3.0-only
// The phone's settings list as iOS draws it (Signal's Settings is the template, the owner 2026-12-01): rounded cards
// on a grouped background, one row per setting with a rounded-square icon in the brand colour, the label at Body size
// (17 on a phone), the value in grey and a chevron where a row opens something; hairlines between rows start at the
// label, and a short grey footnote under a card says what its settings do.

import 'package:flutter/material.dart';

import '../../theme/x_theme.dart';

/// The page behind the cards: iOS's grouped background (a light grey under white cards; in the dark theme the cards
/// are the lighter layer).
Color get insetPageColor => XColors.isDark ? XColors.bg1 : XColors.bg0;

/// The cards themselves.
Color get insetCardColor => XColors.isDark ? XColors.bg2 : XColors.bg1;

/// Apple's minimum tap target is 44; a settings row is a little taller, as Signal's are.
const insetRowHeight = 52.0;

/// The side of a row's icon tile.
const insetIconSide = 32.0;

/// Where a row's label starts, and so where the hairline under it starts.
const _labelStart = 16.0 + insetIconSide + 16.0;

/// One card of rows with an optional footnote under it. Rows that build to nothing are not given a hairline.
class InsetGroup extends StatelessWidget {
  const InsetGroup({super.key, required this.children, this.footer, this.hairlineStart = _labelStart});

  final List<Widget> children;

  /// Where the hairlines between rows start: at the label after an icon tile; a list without icons starts them at the
  /// card's inner edge, 16.
  final double hairlineStart;

  /// Grey text under the card: what the settings in it do.
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (final c in children) {
      if (c is SizedBox && c.child == null && (c.height ?? 0) == 0) continue;
      if (rows.isNotEmpty) rows.add(_Hairline(hairlineStart));
      rows.add(c);
    }
    if (rows.isEmpty && footer == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        if (rows.isNotEmpty)
          ClipRRect(
            borderRadius: BorderRadius.circular(XRadius.xl),
            child: Material(
              color: insetCardColor,
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: rows),
            ),
          ),
        if (footer case final f?)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: DefaultTextStyle.merge(style: insetFootnoteStyle, child: f),
          ),
      ]),
    );
  }
}

/// A row while it is pressed.
Color get insetPressedColor => XColors.isDark ? XColors.bg3 : XColors.bg3.withValues(alpha: 0.8);

/// The footnote under a card.
TextStyle get insetFootnoteStyle => XText.bodyDim.copyWith(color: XColors.textMute);

class _Hairline extends StatelessWidget {
  const _Hairline(this.start);

  final double start;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(left: start),
        child: Divider(height: 0.5, thickness: 0.5, color: XColors.isDark ? XColors.lineStrong : XColors.line),
      );
}

/// The rounded-square icon of a row: white on the brand blue.
class InsetIcon extends StatelessWidget {
  const InsetIcon(this.icon, {super.key});

  final IconData icon;

  @override
  Widget build(BuildContext context) => Container(
        width: insetIconSide,
        height: insetIconSide,
        decoration: BoxDecoration(color: XColors.accentFill, borderRadius: BorderRadius.circular(XRadius.m)),
        alignment: Alignment.center,
        child: Icon(icon, size: 20, color: XColors.onAccent),
      );
}

/// One row: icon, label (and a line under it when needed), the current value in grey, then a chevron when [onTap]
/// opens something, or a [trailing] control such as a switch.
class InsetRow extends StatelessWidget {
  const InsetRow({
    super.key,
    required this.icon,
    required this.label,
    this.subtitle,
    this.value,
    this.trailing,
    this.onTap,
    this.chevron = true,
  });

  final IconData icon;
  final String label;
  final Widget? subtitle;

  /// The current value, in grey before the chevron.
  final Widget? value;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// A chevron when the row has [onTap] and no [trailing]: it opens a page. An action (Lock now) has none.
  final bool chevron;

  @override
  Widget build(BuildContext context) {
    final showChevron = chevron && onTap != null && trailing == null;
    return InkWell(
      onTap: onTap,
      // The row greys while pressed, as iOS's do (the theme has no splash and no highlight)
      highlightColor: insetPressedColor,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: insetRowHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          child: Row(children: [
            InsetIcon(icon),
            const SizedBox(width: 16),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(label, style: XText.body.copyWith(color: XColors.text)),
                if (subtitle case final s?) DefaultTextStyle.merge(style: insetFootnoteStyle, child: s),
              ]),
            ),
            if (value case final v?) ...[
              const SizedBox(width: 8),
              Flexible(
                child: DefaultTextStyle.merge(
                  style: XText.body.copyWith(color: XColors.textMute),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  child: v,
                ),
              ),
            ],
            if (trailing case final t?) ...[const SizedBox(width: 8), t],
            if (showChevron) ...[
              const SizedBox(width: 4),
              Icon(Icons.chevron_right_rounded, size: 24, color: XColors.textMute),
            ],
          ]),
        ),
      ),
    );
  }
}

/// A setting with a choice of a few values: its label, the choice under it at the full width of the card.
class InsetChoice extends StatelessWidget {
  const InsetChoice({super.key, required this.icon, required this.label, required this.choice});

  final IconData icon;
  final String label;
  final Widget choice;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            InsetIcon(icon),
            const SizedBox(width: 16),
            Expanded(child: Text(label, style: XText.body.copyWith(color: XColors.text))),
          ]),
          const SizedBox(height: 12),
          choice,
        ]),
      );
}

/// The look of a choice inside a card: one rounded track, the chosen segment filled with the brand colour.
ButtonStyle insetSegmentStyle() => ButtonStyle(
      visualDensity: VisualDensity.standard,
      minimumSize: const WidgetStatePropertyAll(Size(0, 44)),
      shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(XRadius.l))),
      side: WidgetStatePropertyAll(BorderSide(color: XColors.isDark ? XColors.lineStrong : XColors.line)),
      backgroundColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? XColors.accentFill : (XColors.isDark ? XColors.bg1 : XColors.bg2)),
      foregroundColor:
          WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? XColors.onAccent : XColors.text),
      textStyle: WidgetStatePropertyAll(XText.body.copyWith(fontWeight: FontWeight.w500)),
    );
