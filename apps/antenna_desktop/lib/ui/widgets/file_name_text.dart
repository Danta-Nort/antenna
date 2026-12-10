// SPDX-License-Identifier: AGPL-3.0-only
// A file's name where it may not fit: cut in the middle, never at the end, so the real extension stays in view (D-220
// as amended 2026-12-07). An end ellipsis over `Minutes … director.pdf.html` hides exactly `.html`, the part that says
// what the file is. Finder, Chrome's downloads and Signal on iOS cut a file name in the middle for the same reason.

import 'dart:math' as math;

import 'package:flutter/material.dart';

/// [s] cut to [keep] characters (grapheme clusters, `…` included) by leaving out its middle: about half for each
/// end, and never less than its last extension (`.html`, up to 12 characters) at the end. [s] as it is when it has at
/// most [keep] characters.
String middleEllipsis(String s, int keep) {
  final c = s.characters;
  final n = c.length;
  if (n <= keep) return s;
  final room = math.max(keep - 1, 0);
  final dot = s.lastIndexOf('.');
  final ext = dot <= 0 ? 0 : s.substring(dot).characters.length;
  final tail = math.min(math.max(room ~/ 2, ext <= 12 ? ext : 0), room);
  return '${c.take(room - tail).string}…${c.takeLast(tail).string}';
}

/// One text with a file's name (its title, D-220) and an optional [suffix] (` · 48 KB`) that is never cut: when the
/// name does not fit in [maxLines], its middle is left out ([middleEllipsis]). [textKey] goes to the [Text] drawn, so
/// a test finds the paragraph. Contact data: plain text, no markup.
class FileNameText extends StatelessWidget {
  const FileNameText(this.name, {super.key, this.textKey, this.style, this.maxLines = 1, this.suffix = ''});

  final String name;
  final Key? textKey;
  final TextStyle? style;
  final int maxLines;
  final String suffix;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      var shown = name;
      if (box.maxWidth.isFinite) {
        // The same style, scale, locale and direction the Text below lays out with
        var look = DefaultTextStyle.of(context).style.merge(style);
        if (MediaQuery.boldTextOf(context)) look = look.merge(const TextStyle(fontWeight: FontWeight.bold));
        final defaults = DefaultTextStyle.of(context);
        final painter = TextPainter(
          maxLines: maxLines,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          locale: Localizations.maybeLocaleOf(context),
          textWidthBasis: defaults.textWidthBasis,
          textHeightBehavior: defaults.textHeightBehavior ?? DefaultTextHeightBehavior.maybeOf(context),
        );
        bool fits(String s) {
          painter
            ..text = TextSpan(text: '$s$suffix', style: look)
            ..layout(maxWidth: box.maxWidth);
          return !painter.didExceedMaxLines;
        }

        if (!fits(name)) {
          // The longest middle cut that fits
          var lo = 2, hi = name.characters.length - 1;
          var best = 2;
          while (lo <= hi) {
            final mid = (lo + hi) ~/ 2;
            if (fits(middleEllipsis(name, mid))) {
              best = mid;
              lo = mid + 1;
            } else {
              hi = mid - 1;
            }
          }
          shown = middleEllipsis(name, best);
        }
        painter.dispose();
      }
      return Text('$shown$suffix', key: textKey, maxLines: maxLines, overflow: TextOverflow.ellipsis, style: style);
    });
  }
}
