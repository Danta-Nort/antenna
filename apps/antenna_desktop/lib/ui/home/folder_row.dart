// SPDX-License-Identifier: AGPL-3.0-only
// Chat folders on screen (CONTROL §51, D-230), as Telegram's folder tabs and Bunker's "My places": one row of chips
// under the Chats header that scrolls sideways (All, People, Agents, the owner's own folders, "＋"), each with its
// unread count; on a wide phone screen (iPhone Duo's inner screen) a column of folders beside the chats instead.
// A long press on a chip (a right click on a computer) opens its menu: Rename, Change order, Make main / Don't show
// first, Delete (the owner's own, with Undo for 6 seconds; the chats stay) or Hide (built-in). The word on screen is
// "Folders": a "group" is a group chat (D-173).

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/folders.dart';
import '../../state/messages.dart' show describeError;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../widgets/badges.dart';
import 'folder_sheets.dart';

/// The icons a folder of the owner's own can have: the app's own small set, by name (`folder_set.icon`).
const folderIcons = <String, IconData>{
  'folder': Icons.folder_outlined,
  'star': Icons.star_outline_rounded,
  'heart': Icons.favorite_outline_rounded,
  'home': Icons.home_outlined,
  'family': Icons.family_restroom_rounded,
  'work': Icons.work_outline_rounded,
  'school': Icons.school_outlined,
  'travel': Icons.flight_rounded,
  'shopping': Icons.shopping_bag_outlined,
  'money': Icons.savings_outlined,
  'health': Icons.favorite_border_rounded,
  'sport': Icons.sports_soccer_rounded,
  'games': Icons.sports_esports_outlined,
  'music': Icons.music_note_rounded,
  'code': Icons.code_rounded,
  'bot': Icons.smart_toy_outlined,
};

/// A folder's icon: the built-in ones their own, the owner's from [folderIcons] (a folder without one, or with one
/// this app does not know, the plain folder).
IconData folderIcon(FolderInfo f) => switch (f.id) {
      FolderId.all => Icons.forum_outlined,
      FolderId.people => Icons.person_outline_rounded,
      FolderId.agents => Icons.smart_toy_outlined,
      _ => folderIcons[f.icon] ?? Icons.folder_outlined,
    };

/// A folder's name as shown: the built-in ones in the app's language, the owner's as typed.
String folderTitle(AppLocalizations l, FolderInfo f) => switch (f.id) {
      FolderId.all => l.folderAll,
      FolderId.people => l.folderPeople,
      FolderId.agents => l.folderAgents,
      _ => f.name ?? '',
    };

/// The row of folder chips (narrow screens). [trailing]: the list's own filters after the folders.
class FolderChips extends StatelessWidget {
  const FolderChips({super.key, this.trailing = const []});

  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final shown = m.shownFolder;
    return SingleChildScrollView(
      key: const Key('folder-row'),
      scrollDirection: Axis.horizontal,
      child: Row(children: [
        for (final f in m.rowFolders)
          FolderChip(f, active: f.id == shown, count: m.folderUnread(f.id)),
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Tooltip(
            message: context.l.folderNew,
            child: InkWell(
              key: const Key('folder-add'),
              onTap: () => unawaited(newFolder(context)),
              borderRadius: BorderRadius.circular(20),
              child: Container(
                width: 40,
                height: 36,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: XColors.line),
                ),
                child: Icon(Icons.add_rounded, size: 18, color: XColors.textDim),
              ),
            ),
          ),
        ),
        if (trailing.isNotEmpty) ...[
          Container(width: 1, height: 20, margin: const EdgeInsets.only(right: 8), color: XColors.line),
          ...trailing,
        ],
      ]),
    );
  }
}

/// One folder's chip: its icon, its name (shortened in a narrow place, the icon stays) and its unread count.
class FolderChip extends StatelessWidget {
  const FolderChip(this.f, {super.key, required this.active, required this.count});
  final FolderInfo f;
  final bool active;
  final int count;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.read(context);
    final color = active ? XColors.accent : XColors.textDim;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Semantics(
        selected: active,
        button: true,
        child: InkWell(
          key: Key('folder-chip-${f.id}'),
          onTap: () => m.selectFolder(f.id),
          onLongPress: () => unawaited(showFolderMenu(context, f)),
          onSecondaryTap: () => unawaited(showFolderMenu(context, f)),
          borderRadius: BorderRadius.circular(20),
          child: AnimatedContainer(
            duration: XMotion.fast,
            constraints: const BoxConstraints(minHeight: 36),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(
              color: active ? XColors.accentSoft : null,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: active ? Colors.transparent : XColors.line),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(folderIcon(f), size: 16, color: color),
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 120),
                child: Text(folderTitle(context.l, f),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.label.copyWith(color: color)),
              ),
              if (count > 0) ...[const SizedBox(width: 8), CountBubble(count, key: Key('folder-count-${f.id}'))],
            ]),
          ),
        ),
      ),
    );
  }
}

/// The folders as a column (wide screens): each with its icon, name and count, "＋" at the end.
class FolderColumn extends StatelessWidget {
  const FolderColumn({super.key});

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final shown = m.shownFolder;
    return Material(
      key: const Key('folder-column'),
      color: XColors.bg1,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: Text(l.foldersTitle.toUpperCase(), style: XText.overline),
          ),
          for (final f in m.rowFolders)
            _FolderTile(f, active: f.id == shown, count: m.folderUnread(f.id)),
          ListTile(
            key: const Key('folder-add'),
            dense: true,
            leading: Icon(Icons.add_rounded, color: XColors.accent),
            title: Text(l.folderNew, style: XText.body.copyWith(color: XColors.accent)),
            onTap: () => unawaited(newFolder(context)),
          ),
        ],
      ),
    );
  }
}

class _FolderTile extends StatelessWidget {
  const _FolderTile(this.f, {required this.active, required this.count});
  final FolderInfo f;
  final bool active;
  final int count;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.read(context);
    final color = active ? XColors.accent : XColors.text;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: InkWell(
        key: Key('folder-chip-${f.id}'),
        onTap: () => m.selectFolder(f.id),
        onLongPress: () => unawaited(showFolderMenu(context, f)),
        onSecondaryTap: () => unawaited(showFolderMenu(context, f)),
        borderRadius: BorderRadius.circular(XRadius.l),
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: active ? XColors.accentSoft : null,
            borderRadius: BorderRadius.circular(XRadius.l),
          ),
          child: Row(children: [
            Icon(folderIcon(f), size: 18, color: active ? XColors.accent : XColors.textDim),
            const SizedBox(width: 12),
            Expanded(
              child: Text(folderTitle(context.l, f),
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.body.copyWith(color: color)),
            ),
            if (count > 0) CountBubble(count, key: Key('folder-count-${f.id}')),
          ]),
        ),
      ),
    );
  }
}

/// "＋": the New folder sheet, or a word that there can be no more.
Future<void> newFolder(BuildContext context) async {
  final m = AppScope.read(context);
  if (m.ownFolders.length >= maxFolders) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(context.l.folderLimit)));
    return;
  }
  await showFolderSheet(context);
}

enum _FolderAction { rename, reorder, main, notMain, delete, hide }

/// A folder's menu (a long press on its chip): a sheet on a phone and on a computer alike.
Future<void> showFolderMenu(BuildContext context, FolderInfo f) async {
  final m = AppScope.read(context);
  final l = context.l;
  final isMain = m.mainFolder == f.id;
  Widget item(_FolderAction a, String label, IconData icon, {bool danger = false}) => ListTile(
        key: Key('folder-menu-${a.name}'),
        leading: Icon(icon, color: danger ? XColors.danger : XColors.textDim),
        title: Text(label, style: XText.body.copyWith(color: danger ? XColors.danger : XColors.text)),
        onTap: () => Navigator.of(context).pop(a),
      );
  final a = await showModalBottomSheet<_FolderAction>(
    context: context,
    showDragHandle: true,
    builder: (sheet) => SafeArea(
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(folderTitle(l, f), style: XText.title)),
          if (!f.builtin) item(_FolderAction.rename, l.folderRename, Icons.edit_outlined),
          item(_FolderAction.reorder, l.folderReorder, Icons.reorder_rounded),
          if (f.id != FolderId.all)
            isMain
                ? item(_FolderAction.notMain, l.folderNotMain, Icons.vertical_align_bottom_rounded)
                : item(_FolderAction.main, l.folderMakeMain, Icons.vertical_align_top_rounded),
          if (f.builtin)
            item(_FolderAction.hide, l.folderHide, Icons.visibility_off_outlined)
          else
            item(_FolderAction.delete, l.folderDelete, Icons.delete_outline_rounded, danger: true),
        ]),
      ),
    ),
  );
  if (a == null || !context.mounted) return;
  Object? err;
  switch (a) {
    case _FolderAction.rename:
      return showFolderSheet(context, edit: f);
    case _FolderAction.reorder:
      return showFolderOrder(context);
    case _FolderAction.main:
      err = await m.setMainFolder(f.id);
    case _FolderAction.notMain:
      err = await m.setMainFolder(null);
    case _FolderAction.hide:
      err = await m.hideFolder(f.id);
    case _FolderAction.delete:
      return deleteFolderWithUndo(context, f.id);
  }
  if (err != null && context.mounted) _sayError(context, err);
}

/// Delete with the bar "Folder deleted · Undo" for 6 seconds: the folder leaves the row at once, the daemon deletes it
/// when the bar goes without Undo. The chats stay where they are.
Future<void> deleteFolderWithUndo(BuildContext context, String id) async {
  final m = AppScope.read(context);
  final l = context.l;
  final messenger = ScaffoldMessenger.maybeOf(context);
  m.startFolderDelete(id);
  if (messenger == null) {
    await m.commitFolderDelete(id);
    return;
  }
  final bar = messenger.showSnackBar(SnackBar(
    key: const Key('folder-deleted'),
    content: Text(l.folderDeleted),
    duration: const Duration(seconds: 6),
    // A bar with an action stays until tapped unless told otherwise; this one goes by itself after 6 seconds
    persist: false,
    action: SnackBarAction(key: const Key('folder-undo'), label: l.folderUndo, onPressed: m.undoFolderDelete),
  ));
  final reason = await bar.closed;
  if (reason == SnackBarClosedReason.action) return;
  await m.commitFolderDelete(id);
}

void _sayError(BuildContext context, Object err) =>
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(describeError(context.l, err))));

/// What an empty folder says (§6.6): the owner's own, Agents, People.
class FolderEmpty extends StatelessWidget {
  const FolderEmpty(this.folder, {super.key, this.onOpenCatalog, this.onAdd});

  final String folder;

  /// Agents' "Open catalog" (the phone's Agents tab); absent where there is none.
  final VoidCallback? onOpenCatalog;

  /// People's "Add" (adding a contact).
  final VoidCallback? onAdd;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final (icon, text, button, onTap) = switch (folder) {
      FolderId.agents => (Icons.smart_toy_outlined, l.folderAgentsEmpty, l.folderOpenCatalog, onOpenCatalog),
      FolderId.people => (Icons.person_outline_rounded, l.folderPeopleEmpty, l.folderAdd, onAdd),
      _ => (
          Icons.folder_open_outlined,
          l.folderOwnEmpty,
          l.folderAddChats,
          () {
            final f = m.folderState.byId(folder);
            if (f != null) unawaited(showFolderSheet(context, edit: f));
          }
        ),
    };
    return Padding(
      key: Key('folder-empty-$folder'),
      padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 30, color: XColors.textMute),
        const SizedBox(height: 12),
        Text(text, textAlign: TextAlign.center, style: XText.bodyDim),
        if (onTap != null) ...[
          const SizedBox(height: 16),
          OutlinedButton(key: Key('folder-empty-action-$folder'), onPressed: onTap, child: Text(button)),
        ],
      ]),
    );
  }
}

/// The phone gives the folder views what only it has: the Agents tab (the catalog) for an empty Agents folder.
class FolderActionsScope extends InheritedWidget {
  const FolderActionsScope({super.key, required this.openCatalog, required super.child});

  final VoidCallback openCatalog;

  static FolderActionsScope? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<FolderActionsScope>();

  @override
  bool updateShouldNotify(FolderActionsScope old) => false;
}
