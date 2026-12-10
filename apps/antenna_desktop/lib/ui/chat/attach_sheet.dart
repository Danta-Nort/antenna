// SPDX-License-Identifier: AGPL-3.0-only
// The phone's "+" in every chat, one sheet (D-219): on the iPhone the recent photos at the top (the system's picker in
// one line, ui/phone/photo_strip.dart), whose tap picks a photo or video into the chat's send review like any pick
// (T-29); under it All photos (the full-screen picker, up to 100), then the camera and a file where the chat has them,
// and Cancel. Without the strip and with nothing else to offer, "+" is the library at once, as before.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../theme/x_theme.dart';
import '../widgets/sheet_close.dart';
import 'composer.dart' show PhoneComposerExtras;

/// The strip's height: one line of square thumbnails with room above and below.
const photoStripHeight = 112.0;

/// Shows "+" for a chat. [allPhotos] is the full-screen picker's pick for this chat; [attachPicked] takes what the
/// strip picked (the same way: the chat's send review); [camera] and [file], where the chat has them.
Future<void> showAttachSheet(
  BuildContext context, {
  required Future<void> Function() allPhotos,
  required Future<void> Function(List<String> paths) attachPicked,
  Future<void> Function()? camera,
  Future<void> Function()? file,
}) async {
  final strip = PhoneComposerExtras.photoStrip;
  if (strip == null && camera == null && file == null) return allPhotos();
  final l = context.l;
  final pick = await showModalBottomSheet<Object>(
    context: context,
    backgroundColor: XColors.bg1,
    builder: (sheet) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (strip != null)
          Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 8),
            child: SizedBox(
              key: const Key('composer-plus-strip'),
              height: photoStripHeight,
              child: strip.build(sheet, onPicking: (paths) => Navigator.pop(sheet, _StripPick(paths))),
            ),
          ),
        ListTile(
          key: const Key('composer-plus-photos'),
          leading: Icon(Icons.photo_library_outlined, color: XColors.accent),
          title: Text(strip != null ? l.composerAllPhotos : l.composerPhotos, style: XText.title),
          onTap: () => Navigator.pop(sheet, 'photos'),
        ),
        if (camera != null)
          ListTile(
            key: const Key('composer-plus-camera'),
            leading: Icon(Icons.photo_camera_outlined, color: XColors.accent),
            title: Text(l.composerCamera, style: XText.title),
            onTap: () => Navigator.pop(sheet, 'camera'),
          ),
        if (file != null)
          ListTile(
            key: const Key('composer-plus-file'),
            leading: Icon(Icons.insert_drive_file_outlined, color: XColors.accent),
            title: Text(l.composerFile, style: XText.title),
            onTap: () => Navigator.pop(sheet, 'file'),
          ),
        const SheetCancelTile(),
      ]),
    ),
  );
  if (!context.mounted) return;
  switch (pick) {
    case _StripPick(:final paths):
      final picked = await paths;
      if (!context.mounted) return;
      if (picked.isEmpty) {
        // Tapped, and nothing came (not readable, or its location could not be removed): said, not silent
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(l.composerPhotoNotAdded)));
        return;
      }
      await attachPicked(picked);
    case 'photos':
      await allPhotos();
    case 'camera':
      await camera?.call();
    case 'file':
      await file?.call();
  }
}

/// The strip's pick as the sheet's result: the paths to come (a bare future would be awaited by the route itself).
final class _StripPick {
  const _StripPick(this.paths);
  final Future<List<String>> paths;
}
