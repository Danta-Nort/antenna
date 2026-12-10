// SPDX-License-Identifier: AGPL-3.0-only
// A group's "Photos and videos" (GROUPS.md §7): every photo and video of the group, newest first, as squares, like
// the media grid of WhatsApp's and Signal's group info. A square is the conversation's own picture or video widget
// (the viewer, the player, Save to Photos in its menu), cut to a square.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/chat_media.dart';
import '../chat/circle_bubble.dart';

Future<void> showGroupMedia(BuildContext context, String groupId) =>
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => GroupMediaPage(groupId)));

class GroupMediaPage extends StatelessWidget {
  const GroupMediaPage(this.groupId, {super.key});
  final String groupId;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final files = m.groupMedia(groupId);
    final gallery = [for (final f in files.reversed) if (fileLookOf(m, f) == FileLook.picture) f];
    return Scaffold(
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.groupMediaTitle)),
      body: SafeArea(
        child: files.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    l.groupMediaEmpty,
                    key: const Key('group-media-empty'),
                    textAlign: TextAlign.center,
                    style: XText.body.copyWith(color: XColors.textDim, fontSize: XType.h3),
                  ),
                ),
              )
            : LayoutBuilder(builder: (context, box) {
                const gap = 2.0;
                final n = (box.maxWidth / 128).floor().clamp(3, 8);
                final side = (box.maxWidth - gap * (n - 1)) / n;
                return GridView.builder(
                  key: const Key('group-media-grid'),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: n, mainAxisSpacing: gap, crossAxisSpacing: gap),
                  itemCount: files.length,
                  itemBuilder: (context, i) => MediaSquare(files[i], side: side, gallery: gallery, m: m),
                );
              }),
      ),
    );
  }
}

/// One photo or video as a square: the conversation's own widget for it, cut to the square (the group's media, the
/// phone's All media and its thumbnails).
class MediaSquare extends StatelessWidget {
  const MediaSquare(this.f, {super.key, required this.side, required this.gallery, required this.m});
  final FileInfo f;
  final double side;
  final List<FileInfo> gallery;
  final AppModel m;

  @override
  Widget build(BuildContext context) {
    final Widget inner = switch (fileLookOf(m, f)) {
      FileLook.picture => PictureSquare(f, side: side, gallery: gallery),
      FileLook.video => _cut(ChatVideo(f, maxWidth: side * 2)),
      FileLook.circle => _cut(CircleBubble(f)),
      FileLook.mediaPending => _cut(ChatMediaPending(f, maxWidth: side * 2)),
      FileLook.unsupported => _cut(ChatMediaUnsupported(f)),
      FileLook.mediaFailed => _cut(ChatMediaFailed(f)),
      FileLook.row || FileLook.card || FileLook.voice => _cut(FileRowCompact(f, maxWidth: side * 2)),
    };
    return SizedBox.square(key: Key('group-media-${f.id.substring(0, 8)}'), dimension: side, child: inner);
  }

  /// The conversation's widget, scaled to cover the square.
  Widget _cut(Widget w) => ClipRRect(
        borderRadius: BorderRadius.circular(XRadius.m),
        child: FittedBox(fit: BoxFit.cover, clipBehavior: Clip.hardEdge, child: w),
      );
}
