// SPDX-License-Identifier: AGPL-3.0-only
// Pasting pictures and files into a chat's field on the phone (T-35), the one way every chat's field does it: the
// person's, Support's and an agent's composer, a group's and Note to Self's. The field's menu offers Paste when the
// pasteboard holds pictures or files and no text ([filePasteMenu]), as Signal's, Telegram's and iMessage's fields do;
// what is pasted arrives as copies in the outgoing folder ([PasteFilesIntent]) and goes to the chat's send review
// (T-29), like a picked photo. On the iPhone the menu is the system's: its Paste is the system's own, so iOS does not
// ask "Allow Paste?" (host/paste.dart); elsewhere the menu Flutter draws gets a Paste that reads them on a tap.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/paste.dart';

/// What a chat does with pasted copies: its send review.
typedef PastedFiles = Future<void> Function(List<String> paths);

/// Makes the field under it take pasted pictures and files: the edit menu's Paste ([PasteFilesIntent], from the
/// Runner) and Cmd+V on a keyboard (the field's own paste first: text always goes into the field).
class PasteFilesScope extends StatelessWidget {
  const PasteFilesScope({super.key, required this.onFiles, required this.child});
  final PastedFiles onFiles;
  final Widget child;

  @override
  Widget build(BuildContext context) => Actions(
        actions: {
          PasteFilesIntent: CallbackAction<PasteFilesIntent>(onInvoke: (i) {
            unawaited(onFiles(i.paths));
            return true;
          }),
          PasteTextIntent: _KeyboardPaste(onFiles),
        },
        child: child,
      );
}

/// Cmd+V: the field's own paste, then the pasteboard's pictures and files when it has no text.
class _KeyboardPaste extends ContextAction<PasteTextIntent> {
  _KeyboardPaste(this.onFiles);
  final PastedFiles onFiles;

  @override
  Object? invoke(PasteTextIntent intent, [BuildContext? context]) {
    callingAction?.invoke(intent);
    unawaited(_files());
    return null;
  }

  Future<void> _files() async {
    final reader = ClipboardFiles.instance;
    if (reader == null || await Clipboard.hasStrings()) return;
    final paths = await reader.read();
    if (paths.isNotEmpty) await onFiles(paths);
  }
}

/// The field's menu: the platform's own, with Paste added when the pasteboard holds pictures or files and no text
/// ([ClipboardFiles.available]). On the iPhone the system's menu, whose Paste the Runner answers ([PasteFilesScope]
/// gets the copies); elsewhere the menu Flutter draws, whose Paste reads them and calls [onFiles].
Widget filePasteMenu(BuildContext context, EditableTextState field, {required PastedFiles onFiles}) {
  final reader = ClipboardFiles.instance;
  final offer = reader != null && reader.available.value && !field.widget.readOnly;
  if (SystemContextMenu.isSupportedByField(field)) {
    final items = SystemContextMenu.getDefaultItems(field);
    if (offer && !items.any((i) => i is IOSSystemContextMenuItemPaste)) {
      items.add(const IOSSystemContextMenuItemPaste());
    }
    return SystemContextMenu.editableText(editableTextState: field, items: items);
  }
  final buttons = [...field.contextMenuButtonItems];
  if (offer && !buttons.any((b) => b.type == ContextMenuButtonType.paste)) {
    buttons.add(ContextMenuButtonItem(
      type: ContextMenuButtonType.paste,
      onPressed: () {
        field.hideToolbar();
        unawaited(() async {
          final paths = await reader.read();
          if (paths.isNotEmpty) await onFiles(paths);
        }());
      },
    ));
  }
  return AdaptiveTextSelectionToolbar.buttonItems(anchors: field.contextMenuAnchors, buttonItems: buttons);
}
