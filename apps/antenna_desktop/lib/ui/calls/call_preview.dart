// SPDX-License-Identifier: AGPL-3.0-only
// The small picture of a video call (D-157): this device's own, or the contact's after a swap, in a tile in a corner,
// as FaceTime and WhatsApp show it. It can be held anywhere and dragged, and let go it glides to the nearest corner
// (the direction of a flick counts), clear of the name at the top and the controls at the bottom; a tap swaps it
// with the big picture.

import 'package:flutter/material.dart';

/// Whether a call's picture is shown mirrored: this device's front camera only, as a mirror; its back camera and the
/// contact's picture never, wherever they are shown (full screen or the tile).
bool callMirror({required bool mine, required bool front}) => mine && front;

class CallPreview extends StatefulWidget {
  const CallPreview(
      {super.key, required this.child, this.size = const Size(100, 150), this.top = 72, this.bottom = 88, this.onTap});
  final Widget child;
  final Size size;

  /// A tap on the tile (the call screen swaps the pictures); `null`: a tap does nothing.
  final VoidCallback? onTap;

  /// Space kept free above the top corners (the name and the time) and below the bottom ones (the controls).
  final double top;
  final double bottom;

  @override
  State<CallPreview> createState() => _CallPreviewState();
}

class _CallPreviewState extends State<CallPreview> {
  static const _margin = 12.0;

  /// The corner it rests in: x and y are -1 or 1.
  Alignment _corner = Alignment.topRight;
  Offset? _drag;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        final s = widget.size;
        Offset at(Alignment a) => Offset(a.x < 0 ? _margin : box.maxWidth - s.width - _margin,
            a.y < 0 ? widget.top : box.maxHeight - s.height - widget.bottom);
        final pos = _drag ?? at(_corner);
        return Stack(children: [
          AnimatedPositioned(
            key: const Key('call-preview'),
            duration: _drag == null ? const Duration(milliseconds: 260) : Duration.zero,
            curve: Curves.easeOutCubic,
            left: pos.dx,
            top: pos.dy,
            width: s.width,
            height: s.height,
            child: GestureDetector(
              onTap: widget.onTap,
              onPanStart: (_) => setState(() => _drag = pos),
              onPanUpdate: (d) => setState(() {
                final p = (_drag ?? pos) + d.delta;
                _drag = Offset(p.dx.clamp(0, box.maxWidth - s.width), p.dy.clamp(0, box.maxHeight - s.height));
              }),
              onPanEnd: (d) => setState(() {
                // Where it would coast to in a fifth of a second: a flick towards a corner reaches it.
                final c = (_drag ?? pos) + Offset(s.width / 2, s.height / 2) + d.velocity.pixelsPerSecond * 0.2;
                _corner = Alignment(c.dx < box.maxWidth / 2 ? -1 : 1, c.dy < box.maxHeight / 2 ? -1 : 1);
                _drag = null;
              }),
              child: ClipRRect(borderRadius: BorderRadius.circular(12), child: widget.child),
            ),
          ),
        ]);
      });
}
