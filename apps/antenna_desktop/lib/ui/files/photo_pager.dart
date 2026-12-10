// SPDX-License-Identifier: AGPL-3.0-only
// Paging between photos over the whole screen, the one pager of the full-screen viewer (`image_viewer.dart`) and the
// send review (`send/send_review.dart`), as the iPhone's Photos and Telegram page: each photo is clipped to its own
// page, and a gap of the background runs between two pages while the finger drags. Without it a photo that fills the
// screen's width (a screenshot, a portrait photo on a phone) met its neighbour edge to edge, and mid-swipe the two read
// as one picture sliding over the other.
//
// The framework's [PageView] does the paging, unchanged in its gestures and physics: its viewport is wider than the
// screen by the gap (half past each edge) and each page gives that half back as padding, so a page still follows the
// finger one to one, rests exactly on the screen, and the page's own coordinates are the screen's.

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// The gap between two photos while paging (logical pixels), as Photos shows it.
const photoPageGap = 24.0;

/// A [PageView] of photos with [gap] between pages, each page clipped to itself.
class PhotoPager extends StatelessWidget {
  const PhotoPager(
      {super.key,
      this.pagesKey,
      required this.controller,
      required this.itemCount,
      required this.itemBuilder,
      this.onPageChanged,
      this.physics,
      this.pageSnapping = true,
      this.dragStartBehavior = DragStartBehavior.start,
      this.gap = photoPageGap});

  /// The key of the [PageView] itself.
  final Key? pagesKey;
  final PageController controller;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final ValueChanged<int>? onPageChanged;
  final ScrollPhysics? physics;
  final bool pageSnapping;
  final DragStartBehavior dragStartBehavior;
  final double gap;

  @override
  Widget build(BuildContext context) => ClipRect(
        child: LayoutBuilder(
          builder: (context, box) => OverflowBox(
            minWidth: box.maxWidth + gap,
            maxWidth: box.maxWidth + gap,
            child: PageView.builder(
              key: pagesKey,
              controller: controller,
              physics: physics,
              pageSnapping: pageSnapping,
              dragStartBehavior: dragStartBehavior,
              onPageChanged: onPageChanged,
              itemCount: itemCount,
              itemBuilder: (context, i) => Padding(
                key: ValueKey('photo-page-$i'),
                padding: EdgeInsets.symmetric(horizontal: gap / 2),
                // What a page draws (a zoomed photo, a hero landing) stays inside the page
                child: ClipRect(child: itemBuilder(context, i)),
              ),
            ),
          ),
        ),
      );
}
