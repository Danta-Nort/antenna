// SPDX-License-Identifier: AGPL-3.0-only
// What the owner can do with a file wherever it shows (D-UI-46): Open it with its app, Show in Finder, Save as…, Copy
// the picture, Copy path, the safe preview, Cancel sending. The same list in the right-click menu and behind the ⋯
// button of a row, a picture and a viewer, and each one works whether or not a picture of the file could be shown.
//
// Open, Show in Finder and Copy path need the file on this computer: a received one the daemon saved, or a sent one
// where the person's own file still is. Save as… copies that file, or, for a picture with no file here, saves the
// picture the window shows (the daemon's rebuilt preview, or the window's preview copy of what it sent). Copy puts that
// picture on the clipboard. Nothing here ever reads a received file the daemon has not saved.
//
// A camera photo or video (D-165) offers the original first (Save as…; on the iPhone Share… and Save to Photos, which
// keep HEIC and HDR), then a compatible copy made on this device by the OS (JPEG, or MP4 with H.264 and SDR): Save as
// compatible on a computer, Share as compatible on the iPhone. The original is never replaced.
//
// On the phone any saved picture goes to Photos. Forward sends the file as it is (the original, never re-encoded) to
// another chat or a group through the message's one Forward (`forwardFlow`), so a received file need not be saved
// first; the daemon refuses one not checked yet or not clean, and the snackbar says why (D-165, D-216).

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/image_actions.dart';
import '../../host/media_show.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/camera_media.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../chat/message_menu.dart' show MessageMenuScope, forwardFlow;
import '../chat/message_targets.dart' show forwardTargetOfFile;
import '../chat/reactions.dart' show ReactionMenuAction;
import 'file_actions.dart';
import 'image_thumbnail.dart';
import 'preview_dialog.dart';

/// One action on a file.
enum FileAction { open, reveal, saveAs, saveCompatible, saveToPhotos, share, forward, copyImage, copyPath, preview, withdraw }

/// What [f] offers here, in menu order.
List<FileAction> fileActionsOf(AppModel m, FileInfo f) {
  final local = m.localFileOf(f) != null;
  final picture = showsThumbnail(m, f) && imagePreviewReady(f);
  final show = MediaShow.instance;
  // A camera file this device's OS can convert or hand on (D-165): the same gate as showing it.
  final camera = show != null && cameraOriginalOf(m, f) != null;
  final phone = show?.canShare ?? false;
  return [
    if (local && !phone) FileAction.open,
    if (local && !phone) FileAction.reveal,
    if ((local || picture) && !phone) FileAction.saveAs,
    if ((camera || (picture && local && cameraMediaOf(f) == null)) && show != null && show.canSaveToPhotos)
      FileAction.saveToPhotos,
    if (local && phone) FileAction.share,
    // Forward goes through the message's own path (D-216): a received file need not be saved first; the daemon says
    // when it is not checked yet or not clean
    if (local || forwardTargetOfFile(m, f) != null) FileAction.forward,
    if (camera) FileAction.saveCompatible,
    // The picture shown for a camera photo is a JPEG display copy, not the PNG the clipboard takes. A phone has no
    // clipboard tool to start (iOS starts no processes): Share hands the photo on there.
    if (picture && cameraMediaOf(f) == null && !phone) FileAction.copyImage,
    if (local && !phone) FileAction.copyPath,
    // The daemon's safe preview of a received file that is not a picture (text, a PDF's pages, a document's text).
    if (f.incoming && !isImageFile(f) && (f.state == 'checked' || f.state == 'accepted')) FileAction.preview,
    if (!f.incoming && f.state == 'sent' && m.fileWithdrawSupported) FileAction.withdraw,
  ];
}

/// The label of [a] on [f] (a compatible copy names its format).
String fileActionLabel(AppLocalizations l, FileAction a, [FileInfo? f]) => switch (a) {
      FileAction.open => l.filesOpenFile,
      FileAction.reveal => Platform.isMacOS ? l.filesShowInFinder : l.filesShowInFolder,
      FileAction.saveAs => l.filesSaveAs,
      FileAction.saveCompatible => (MediaShow.instance?.canShare ?? false)
          ? l.filesShareCompatible(compatibleFormat(_kindOf(f)))
          : l.filesSaveCompatible(compatibleFormat(_kindOf(f))),
      FileAction.saveToPhotos => l.filesSaveToPhotos,
      FileAction.share => l.filesShare,
      FileAction.forward => l.filesForward,
      FileAction.copyImage => l.filesCopyImage,
      FileAction.copyPath => l.filesCopyPath,
      FileAction.preview => l.filesSafePreview,
      FileAction.withdraw => l.filesWithdraw,
    };

CameraMedia _kindOf(FileInfo? f) => (f == null ? null : cameraMediaOf(f)) ?? CameraMedia.photo;

IconData fileActionIcon(FileAction a) => switch (a) {
      FileAction.open => Icons.open_in_new_rounded,
      FileAction.reveal => Icons.folder_open_outlined,
      FileAction.saveAs => Icons.save_alt_rounded,
      FileAction.saveCompatible => Icons.transform_rounded,
      FileAction.saveToPhotos => Icons.photo_library_outlined,
      FileAction.share => Icons.ios_share_rounded,
      FileAction.forward => Icons.forward_rounded,
      FileAction.copyImage => Icons.content_copy_rounded,
      FileAction.copyPath => Icons.link_rounded,
      FileAction.preview => Icons.visibility_outlined,
      FileAction.withdraw => Icons.undo_rounded,
    };

void _say(ScaffoldMessengerState? messenger, String text) =>
    messenger?.showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 3)));

/// Run [a] on [f]; the outcome is said in a snackbar when it is not visible by itself.
Future<void> runFileAction(BuildContext context, FileInfo f, FileAction a) async {
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final path = m.localFileOf(f);
  switch (a) {
    case FileAction.open:
      if (path == null || !await m.openLocalFile(path)) _say(messenger, l.filesOpenFailed);
    case FileAction.reveal:
      if (path == null || !await m.revealLocalFile(path)) _say(messenger, l.filesOpenFailed);
    case FileAction.copyPath:
      if (path == null) return;
      await Clipboard.setData(ClipboardData(text: path));
      _say(messenger, l.filesPathCopied);
    case FileAction.copyImage:
      final bytes = await loadImageBytes(context, f);
      final ok = bytes != null && await ImageActions.instance.copyPng(bytes);
      _say(messenger, ok ? l.filesImageCopied : l.filesCopyFailed);
    case FileAction.saveAs:
      if (!context.mounted) return;
      await saveFileAs(context, f);
    case FileAction.saveCompatible:
      if (!context.mounted) return;
      await saveCompatibleCopy(context, f);
    case FileAction.saveToPhotos:
      final original = cameraOriginalOf(m, f) ?? path;
      final show = MediaShow.instance;
      if (original == null || show == null) {
        _say(messenger, l.filesSaveFailed);
        return;
      }
      try {
        await show.saveToPhotos(original);
        _say(messenger, l.filesSavedToPhotos);
      } on MediaShowException catch (e) {
        _say(messenger, e.reason == MediaShowFailure.photosDenied ? l.filesPhotosDenied : l.filesSaveFailed);
      }
    case FileAction.share:
      final show = MediaShow.instance;
      if (path == null || show == null) {
        _say(messenger, l.filesSaveFailed);
        return;
      }
      try {
        await show.share(path);
      } on MediaShowException {
        _say(messenger, l.filesSaveFailed);
      }
    case FileAction.forward:
      // The one Forward of every message (`forwardFlow`): the daemon sends the file as it is, never re-encoded
      final t = forwardTargetOfFile(m, f);
      if (!context.mounted) return;
      if (t == null) {
        _say(messenger, l.filesSaveFailed);
        return;
      }
      await forwardFlow(context, [t]);
    case FileAction.preview:
      await showFilePreview(context, f, level: m.contactById(f.linkId)?.trust ?? 0);
    case FileAction.withdraw:
      await withdrawFileFlow(context, f);
  }
}

/// The name a picture with no file here is saved under: its own stem with `.png` (the bytes are a PNG).
String pictureSaveName(String name) {
  final dot = name.lastIndexOf('.');
  return '${dot > 0 ? name.substring(0, dot) : name}.png';
}

/// Save as…: the file itself when it is on this computer, else the picture shown for it. `true` when saved.
Future<bool> saveFileAs(BuildContext context, FileInfo f) async {
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final path = m.localFileOf(f);
  final bytes = path == null ? await loadImageBytes(context, f) : null;
  if (path == null && bytes == null) {
    _say(messenger, l.filesSaveFailed);
    return false;
  }
  final name = path == null ? pictureSaveName(f.name) : (f.savedAs ?? f.name);
  final to = await ImageActions.instance.saveLocation(name);
  if (to == null) return false;
  try {
    if (path != null) {
      await File(path).copy(to);
    } else {
      await File(to).writeAsBytes(bytes!, flush: true);
    }
  } on FileSystemException {
    _say(messenger, l.filesSaveFailed);
    return false;
  }
  _say(messenger, l.filesSavedAs(to));
  return true;
}

/// Save as compatible (a computer) or Share as compatible (the iPhone): the OS makes a JPEG or MP4 of the original in
/// a temporary folder, the owner saves or shares that copy, and the copy is deleted. The original is never touched; a
/// copy the OS cannot make says so. `true` when saved or shared.
Future<bool> saveCompatibleCopy(BuildContext context, FileInfo f) async {
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final original = cameraOriginalOf(m, f);
  final kind = cameraMediaOf(f);
  final show = MediaShow.instance;
  if (original == null || kind == null || show == null) {
    _say(messenger, l.filesSaveFailed);
    return false;
  }
  final format = compatibleFormat(kind);
  // A video takes a while: say so at once (the snackbar of the result replaces it).
  if (kind == CameraMedia.video) {
    messenger?.showSnackBar(SnackBar(
        key: const Key('file-converting'), content: Text(l.filesConverting(format)), duration: const Duration(minutes: 10)));
  }
  String? copy;
  try {
    copy = await show.compatibleCopy(original);
  } on MediaShowException catch (e) {
    debugPrint('files: ${f.id.substring(0, 8)}: no compatible copy: $e');
    messenger?.hideCurrentSnackBar();
    _say(messenger, l.filesConvertFailed(format));
    return false;
  }
  messenger?.hideCurrentSnackBar();
  try {
    if (show.canShare) {
      return await show.share(copy);
    }
    final to = await ImageActions.instance.saveLocation(compatibleName(f.savedAs ?? f.name, kind));
    if (to == null) return false;
    try {
      await File(copy).copy(to);
    } on FileSystemException {
      _say(messenger, l.filesSaveFailed);
      return false;
    }
    _say(messenger, l.filesSavedAs(to));
    return true;
  } on MediaShowException {
    _say(messenger, l.filesSaveFailed);
    return false;
  } finally {
    await show.discard(copy);
  }
}

/// The menu at [position] (global): the right-click menu of a row or a picture.
Future<void> showFileMenu(BuildContext context, FileInfo f, Offset position) async {
  final m = AppScope.read(context);
  final l = context.l;
  final actions = fileActionsOf(m, f);
  if (actions.isEmpty) return;
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final chosen = await showMenu<FileAction>(
    context: context,
    position: RelativeRect.fromRect(position & const Size(1, 1), Offset.zero & overlay.size),
    items: [
      // The file's full name, its format included, as the contact sent it (the bubble shows its title, D-220)
      PopupMenuItem<FileAction>(
        key: const Key('file-menu-name'),
        enabled: false,
        height: 32,
        child: Text(f.savedAs ?? f.name, maxLines: 2, overflow: TextOverflow.ellipsis, style: XText.meta),
      ),
      const PopupMenuDivider(height: 8),
      for (final a in actions)
        PopupMenuItem(
          key: Key('file-menu-${a.name}'),
          value: a,
          height: 36,
          child: Row(children: [
            Icon(fileActionIcon(a), size: 16),
            const SizedBox(width: 12),
            Text(fileActionLabel(l, a, f)),
          ]),
        ),
    ],
  );
  if (chosen != null && context.mounted) await runFileAction(context, f, chosen);
}

/// The ⋯ button: the same menu, for a mouse without a right button and for keyboard users.
class FileMenuButton extends StatelessWidget {
  const FileMenuButton(this.f, {super.key, this.color, this.size = 18});
  final FileInfo f;
  final Color? color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    if (fileActionsOf(m, f).isEmpty) return const SizedBox.shrink();
    return Builder(
      builder: (context) => IconButton(
        key: Key('file-more-${f.id.substring(0, 8)}'),
        tooltip: context.l.filesMore,
        visualDensity: VisualDensity.compact,
        iconSize: size,
        color: color,
        onPressed: () {
          final box = context.findRenderObject()! as RenderBox;
          showFileMenu(context, f, box.localToGlobal(box.size.bottomLeft(Offset.zero)));
        },
        icon: const Icon(Icons.more_horiz_rounded),
      ),
    );
  }
}

/// Right-click (or a two-finger click) on [child] opens [f]'s menu where the pointer is; on a touch screen, a long
/// press does (the phone has no pointer: Save to Photos and Share live there, D-165).
class FileContextMenu extends StatelessWidget {
  const FileContextMenu(this.f, {super.key, required this.child});
  final FileInfo f;
  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.deferToChild,
        onSecondaryTapUp: (d) => _menu(context, d.globalPosition),
        onLongPressStart: (d) => _menu(context, d.globalPosition),
        child: child,
      );

  /// In a chat's row the message's menu (Reply, Forward, Delete…, T-30) with this file's menu as its last row;
  /// anywhere else (Media and files) the file's menu.
  void _menu(BuildContext context, Offset at) {
    final scope = MessageMenuScope.maybeOf(context);
    if (scope == null) {
      showFileMenu(context, f, at);
      return;
    }
    scope.open(context, at, file: f, extra: [
      ReactionMenuAction(
        key: const Key('message-menu-file'),
        icon: Icons.more_horiz_rounded,
        label: context.l.reactionFileMenu,
        onSelected: () => showFileMenu(context, f, at),
      ),
    ]);
  }
}
