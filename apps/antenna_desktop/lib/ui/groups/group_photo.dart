// SPDX-License-Identifier: AGPL-3.0-only
// The group's name and photo, for its admin (D-175), as Signal's and WhatsApp's group info do it: tap the picture for
// "Choose photo" / "Remove photo", tap the pencil for the name. A photo is picked from the phone's library (a file on a
// computer), placed in the circle like a profile picture, and the daemon gets a 512 × 512 PNG of the visible square
// from the staging folder; it checks it and sends only a picture rebuilt from its pixels to the members, who show it
// only after their own check. Only the admin sees these controls; the daemon refuses anyone else anyway.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../host/outgoing_staging.dart';
import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../files/file_actions.dart' show FileChooser;
import '../phone/media_chooser.dart';
import '../pictures/photo_crop.dart';
import '../pictures/picture_picker.dart' show PhotoChooser, describePictureError;
import '../widgets/sheet_close.dart';

/// The admin's sheet on the group's picture: choose a photo, or remove the current one.
Future<void> showGroupPhotoSheet(BuildContext context, GroupInfo g) async {
  final l = context.l;
  final m = AppScope.read(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final nav = Navigator.of(context);
  final choice = await showModalBottomSheet<String>(
    context: context,
    backgroundColor: XColors.bg1,
    builder: (s) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          key: const Key('group-photo-choose'),
          leading: Icon(Icons.photo_library_outlined, color: XColors.accent),
          title: Text(l.groupPhotoChoose, style: XText.title),
          onTap: () => Navigator.pop(s, 'choose'),
        ),
        if (g.photo != null)
          ListTile(
            key: const Key('group-photo-remove'),
            leading: Icon(Icons.delete_outline, color: XColors.danger),
            title: Text(l.groupPhotoRemove, style: XText.title.copyWith(color: XColors.danger)),
            onTap: () => Navigator.pop(s, 'remove'),
          ),
        const SheetCancelTile(),
      ]),
    ),
  );
  switch (choice) {
    case 'remove':
      try {
        await m.setGroupPhoto(g.groupId, remove: true);
      } on XClientException catch (e) {
        messenger?.showSnackBar(SnackBar(content: Text(describePictureError(l, e))));
      }
    case 'choose':
      final path = await _pick(l);
      if (path == null) return;
      ui.Image? image;
      String? error;
      try {
        final f = File(path);
        if (await f.length() > photoMaxBytes) {
          error = l.pictureErrTooLarge;
        } else {
          image = await decodePhoto(await f.readAsBytes());
        }
      } on Object catch (e) {
        debugPrint('group photo: open: $e');
        error = l.pictureErrOpen;
      }
      if (image == null) {
        messenger?.showSnackBar(SnackBar(content: Text(error ?? l.pictureErrOpen)));
        return;
      }
      await nav.push<void>(MaterialPageRoute(builder: (_) => GroupPhotoPage(groupId: g.groupId, image: image!)));
  }
}

/// The phone's photo library (the original, D-159), or an image file on a computer.
Future<String?> _pick(AppLocalizations l) {
  final chooser = FileChooser.instance;
  if (chooser is PhoneMediaChooser) return chooser.pick(l.pictureChoose);
  return PhotoChooser.instance.pick(label: l.pictureImages, confirm: l.pictureChoose);
}

/// Placing the picked photo in the circle; "Use photo" sets it.
class GroupPhotoPage extends StatefulWidget {
  const GroupPhotoPage({super.key, required this.groupId, required this.image});
  final String groupId;
  final ui.Image image;

  @override
  State<GroupPhotoPage> createState() => _GroupPhotoPageState();
}

class _GroupPhotoPageState extends State<GroupPhotoPage> {
  static const _viewport = 300.0;
  late final TransformationController _crop = TransformationController(coverMatrix(widget.image, _viewport));
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _crop.dispose();
    widget.image.dispose();
    super.dispose();
  }

  Future<void> _use() async {
    final m = AppScope.read(context);
    final l = context.l;
    final nav = Navigator.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    final staging = OutgoingStaging.instance;
    StagedFile? staged;
    try {
      final png = await renderSquarePng(widget.image, visibleSquare(_crop.value, widget.image, _viewport));
      staged = staging?.stageBytes(png, 'group.png');
    } on Object catch (e) {
      debugPrint('group photo: render: $e');
    }
    if (staged == null) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = l.pictureErrStage;
        });
      }
      return;
    }
    String? error;
    try {
      await m.setGroupPhoto(widget.groupId, path: staged.path);
    } on XClientException catch (e) {
      error = describePictureError(l, e);
    } finally {
      staging?.release(staged.path);
    }
    if (!mounted) return;
    if (error == null) {
      nav.pop();
      return;
    }
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return Scaffold(
      backgroundColor: XColors.bg1,
      appBar: AppBar(backgroundColor: XColors.bg1, title: Text(l.groupPhotoTitle)),
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 24), children: [
          Text(l.groupPhotoHint, style: XText.bodyDim),
          const SizedBox(height: 16),
          Center(child: PhotoCropView(image: widget.image, controller: _crop, viewport: _viewport)),
          if (_error case final e?) ...[
            const SizedBox(height: 12),
            Text(e, key: const Key('group-photo-error'), style: XText.body.copyWith(color: XColors.danger)),
          ],
          const SizedBox(height: 20),
          FilledButton(
            key: const Key('group-photo-use'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _busy ? null : () => unawaited(_use()),
            child: Text(l.pictureUseThisPhoto, style: const TextStyle(fontSize: XType.h3, fontWeight: FontWeight.w600)),
          ),
        ]),
      ),
    );
  }
}

/// The admin's dialog for a new name; `null` when closed.
Future<String?> askGroupName(BuildContext context, String current) => showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(current),
    );

class _NameDialog extends StatefulWidget {
  const _NameDialog(this.current);
  final String current;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _c = TextEditingController(text: widget.current);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _save() {
    final v = _c.text.trim();
    if (v.isEmpty || v == widget.current) {
      Navigator.pop(context);
      return;
    }
    Navigator.pop(context, v);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    return AlertDialog(
      title: Text(l.groupNameLabel),
      content: TextField(
        key: const Key('group-name-field'),
        controller: _c,
        autofocus: true,
        maxLength: 64,
        textCapitalization: TextCapitalization.sentences,
        decoration: InputDecoration(hintText: l.groupNameHint),
        onSubmitted: (_) => _save(),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.commonCancel)),
        FilledButton(key: const Key('group-name-save'), onPressed: _save, child: Text(l.commonSave)),
      ],
    );
  }
}
