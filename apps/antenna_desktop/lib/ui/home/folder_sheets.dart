// SPDX-License-Identifier: AGPL-3.0-only
// The chat folders' sheets (CONTROL §51, D-230), each one sheet as Bunker's "My places": New folder (and the same sheet
// to rename a folder or add chats to it: a name of up to 24 characters, an icon of the app's set, every chat with a
// tick and a search, people and agents together with the agents marked, ✓ to confirm), Change order (a list with drag
// handles; ✓ saves, so a slip of the finger on the narrow outer screen of iPhone Duo never reorders anything by
// itself), Add to folder (the owner's folders with ticks, from a chat's menu) and Settings → Chats → "Show first".
// What a sheet holds that must survive folding the phone lives in the model (the order being dragged); the sheets are
// routes above the screen that changes layout, so they stay open.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/chat_rows.dart';
import '../../state/folders.dart';
import '../../state/messages.dart' show describeError;
import '../../theme/x_theme.dart';
import '../app_scope.dart';
import '../groups/group_rows.dart' show GroupAvatar;
import '../widgets/contact_name.dart';
import '../widgets/inset_group.dart';
import '../widgets/person_avatar.dart';
import '../widgets/sheet_close.dart';
import 'folder_row.dart';

/// The sheet's ✓: the confirming action, as a filled round button with its name for screen readers.
class _DoneButton extends StatelessWidget {
  const _DoneButton({required this.onPressed});
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: IconButton.filled(
          key: const Key('folder-sheet-done'),
          tooltip: context.l.commonDone,
          onPressed: onPressed,
          icon: const Icon(Icons.check_rounded),
        ),
      );
}

/// New folder ([edit] absent), or the same sheet for [edit]: its name, icon and chats. [preset]: chats ticked at the
/// start (a chat's "Add to folder…" → New folder).
Future<void> showFolderSheet(BuildContext context, {FolderInfo? edit, List<String> preset = const []}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheet) => SizedBox(
        height: MediaQuery.sizeOf(sheet).height * 0.9,
        child: _FolderSheet(edit: edit, preset: preset),
      ),
    );

class _FolderSheet extends StatefulWidget {
  const _FolderSheet({this.edit, this.preset = const []});
  final FolderInfo? edit;
  final List<String> preset;

  @override
  State<_FolderSheet> createState() => _FolderSheetState();
}

class _FolderSheetState extends State<_FolderSheet> {
  late final _name = TextEditingController(text: widget.edit?.name ?? '');
  final _search = TextEditingController();
  late String? _icon = widget.edit?.icon;
  late final Set<String> _chats = {...?widget.edit?.chats, ...widget.preset};
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final m = AppScope.read(context);
    final name = _name.text.trim();
    setState(() {
      _saving = true;
      _error = null;
    });
    // In the order the list shows them
    final chats = [for (final (row, _) in _rows(m)) if (_chats.contains(row)) row];
    final edit = widget.edit;
    final err = edit == null
        ? await m.createFolder(name, icon: _icon, chats: chats)
        : await m.editFolder(edit.id, name: name, icon: _icon ?? '', chats: chats);
    if (!mounted) return;
    if (err == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _saving = false;
      _error = describeError(context.l, err);
    });
  }

  /// Every chat that can be in a folder, as the list has them: contacts, then groups.
  List<(String, String)> _rows(AppModel m) => [
        for (final c in m.contacts)
          if (!c.blocked) (personRowId(c.linkId), contactName(context.l, c)),
        if (m.groupsSupported == true)
          for (final g in m.listedGroups) (groupRowId(g.groupId), g.name),
      ];

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final q = _search.text.trim().toLowerCase();
    final rows = [
      for (final (row, name) in _rows(m))
        if (q.isEmpty || name.toLowerCase().contains(q)) (row, name),
    ];
    final name = _name.text.trim();
    final ok = name.isNotEmpty && name.runes.length <= maxFolderName && !_saving;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        const SheetCloseButton(),
        Expanded(
          child: Text(widget.edit == null ? l.folderNew : l.folderEdit,
              key: const Key('folder-sheet-title'), textAlign: TextAlign.center, style: XText.title),
        ),
        _DoneButton(onPressed: ok ? () => unawaited(_save()) : null),
      ]),
      Expanded(
        child: ListView(
          key: const Key('folder-sheet-list'),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            TextField(
              key: const Key('folder-name'),
              controller: _name,
              autofocus: widget.edit == null,
              maxLength: maxFolderName,
              textCapitalization: TextCapitalization.sentences,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(labelText: l.folderName, errorText: _error),
            ),
            const SizedBox(height: 4),
            Text(l.folderIcon.toUpperCase(), style: XText.overline),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final e in folderIcons.entries)
                _IconChoice(e.key, e.value, selected: (_icon ?? 'folder') == e.key, onTap: () {
                  setState(() => _icon = e.key);
                }),
            ]),
            const SizedBox(height: 16),
            Text(l.folderChats.toUpperCase(), style: XText.overline),
            const SizedBox(height: 8),
            TextField(
              key: const Key('folder-search'),
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: l.listSearchHint,
                prefixIcon: const Icon(Icons.search, size: 18),
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            for (final (row, title) in rows) _ChatPick(row, title, picked: _chats.contains(row), onChanged: (on) {
              setState(() => on ? _chats.add(row) : _chats.remove(row));
            }),
          ],
        ),
      ),
    ]);
  }
}

class _IconChoice extends StatelessWidget {
  const _IconChoice(this.id, this.icon, {required this.selected, required this.onTap});
  final String id;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        selected: selected,
        button: true,
        label: id,
        child: InkWell(
          key: Key('folder-icon-$id'),
          onTap: onTap,
          borderRadius: BorderRadius.circular(XRadius.m),
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: selected ? XColors.accentSoft : XColors.bg2,
              borderRadius: BorderRadius.circular(XRadius.m),
              border: Border.all(color: selected ? XColors.accent : Colors.transparent),
            ),
            child: Icon(icon, size: 22, color: selected ? XColors.accent : XColors.textDim),
          ),
        ),
      );
}

/// One chat with its tick: its picture, its name, and "Agent" when it sorts into Agents.
class _ChatPick extends StatelessWidget {
  const _ChatPick(this.row, this.title, {required this.picked, required this.onChanged});
  final String row;
  final String title;
  final bool picked;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final agent = m.rowIsAgent(row);
    final c = row.startsWith('link:') ? m.contactById(row.substring(5)) : null;
    final g = c == null ? m.groupById(row.substring(6)) : null;
    return CheckboxListTile(
      key: Key('folder-pick-$row'),
      value: picked,
      onChanged: (v) => onChanged(v ?? false),
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.trailing,
      secondary: c != null
          ? PersonAvatar(c, size: 36)
          : GroupAvatar(g?.name ?? title, picture: g == null ? null : m.groupPicture(g.photo), size: 36),
      title: Row(children: [
        Flexible(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.body)),
        if (agent) ...[
          const SizedBox(width: 8),
          Container(
            key: Key('folder-pick-agent-$row'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(color: XColors.accentSoft, borderRadius: BorderRadius.circular(6)),
            child: Text(context.l.folderAgentMark, style: XText.meta.copyWith(color: XColors.accent)),
          ),
        ],
      ]),
    );
  }
}

/// Change order: every folder (the hidden ones too, which can be shown again here) with a drag handle; ✓ saves. The
/// order being dragged is the model's, so folding the phone keeps it.
Future<void> showFolderOrder(BuildContext context) async {
  final m = AppScope.read(context);
  m.folderOrderDraft ??= [
    for (final f in m.folderState.folders)
      if (f.id != m.folderUndoing) f.id,
  ];
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (sheet) => SizedBox(height: MediaQuery.sizeOf(sheet).height * 0.8, child: const _OrderSheet()),
  );
  // Closed with ✓ or without: the next opening starts from the daemon's order
  m.folderOrderDraft = null;
}

class _OrderSheet extends StatelessWidget {
  const _OrderSheet();

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final draft = m.folderOrderDraft ?? const <String>[];
    final folders = [
      for (final id in draft) ?m.folderState.byId(id),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        const SheetCloseButton(),
        Expanded(
            child: Text(l.folderReorder,
                key: const Key('folder-order-title'), textAlign: TextAlign.center, style: XText.title)),
        _DoneButton(onPressed: () async {
          final ids = [for (final f in folders) f.id];
          final err = await m.orderFolders(ids);
          if (!context.mounted) return;
          if (err != null) {
            ScaffoldMessenger.maybeOf(context)
                ?.showSnackBar(SnackBar(content: Text(describeError(context.l, err))));
            return;
          }
          Navigator.of(context).pop();
        }),
      ]),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text(l.folderReorderHint, style: XText.bodyDim),
      ),
      Expanded(
        child: ReorderableListView(
          key: const Key('folder-order-list'),
          buildDefaultDragHandles: false,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          onReorderItem: (from, to) {
            final ids = [for (final f in folders) f.id];
            final id = ids.removeAt(from);
            ids.insert(to, id);
            m.folderOrderDraft = ids;
            m.safeNotify();
          },
          children: [
            for (final (i, f) in folders.indexed)
              ListTile(
                key: Key('folder-order-${f.id}'),
                leading: Icon(folderIcon(f), color: f.hidden ? XColors.textMute : XColors.textDim),
                title: Text(folderTitle(l, f),
                    style: XText.body.copyWith(color: f.hidden ? XColors.textMute : XColors.text)),
                subtitle: f.hidden ? Text(l.folderHidden, style: XText.meta) : null,
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (f.hidden)
                    TextButton(
                      key: Key('folder-show-${f.id}'),
                      onPressed: () => unawaited(m.hideFolder(f.id, hidden: false)),
                      child: Text(l.folderShow),
                    ),
                  ReorderableDragStartListener(
                    index: i,
                    child: Padding(
                      key: Key('folder-order-handle-${f.id}'),
                      padding: const EdgeInsets.all(12),
                      child: Icon(Icons.drag_handle_rounded, color: XColors.textDim),
                    ),
                  ),
                ]),
              ),
          ],
        ),
      ),
    ]);
  }
}

/// "Add to folder…" from a chat's menu: the owner's folders with a tick each (a change applies at once), and New
/// folder with the chat ticked.
Future<void> showAddToFolder(BuildContext context, String row) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheet) => _AddToFolderSheet(row, opener: context),
    );

class _AddToFolderSheet extends StatelessWidget {
  const _AddToFolderSheet(this.row, {required this.opener});
  final String row;

  /// Where the sheet came from: New folder opens there once this sheet is closed.
  final BuildContext opener;

  @override
  Widget build(BuildContext context) {
    final m = AppScope.of(context);
    final l = context.l;
    final own = m.ownFolders;
    return SafeArea(
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          ListTile(title: Text(l.chatAddToFolder, key: const Key('add-to-folder-title'), style: XText.title)),
          if (own.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(l.folderNoneOwn, style: XText.bodyDim),
            ),
          for (final f in own)
            CheckboxListTile(
              key: Key('add-to-folder-${f.id}'),
              value: f.chats.contains(row),
              secondary: Icon(folderIcon(f), color: XColors.textDim),
              title: Text(folderTitle(l, f), style: XText.body),
              onChanged: (v) async {
                final err = await m.setChatInFolder(f.id, row, v ?? false);
                if (err != null && context.mounted) {
                  ScaffoldMessenger.maybeOf(context)
                      ?.showSnackBar(SnackBar(content: Text(describeError(context.l, err))));
                }
              },
            ),
          if (own.length < maxFolders)
            ListTile(
              key: const Key('add-to-folder-new'),
              leading: Icon(Icons.create_new_folder_outlined, color: XColors.accent),
              title: Text(l.folderNew, style: XText.body.copyWith(color: XColors.accent)),
              onTap: () {
                Navigator.of(context).pop();
                if (opener.mounted) unawaited(showFolderSheet(opener, preset: [row]));
              },
            ),
          const SheetCancelTile(),
        ]),
      ),
    );
  }
}

/// Settings → Chats → "Show first": Nothing (the default) or one folder, whose chats come first in All under its name.
class FoldersMainSetting extends StatelessWidget {
  const FoldersMainSetting({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    final main = m.mainFolder;
    final f = main == null ? null : m.folderState.byId(main);
    return InsetGroup(
      footer: Text(l.folderShowFirstHint),
      children: [
        InsetRow(
          key: const Key('folders-main-setting'),
          icon: Icons.vertical_align_top_rounded,
          label: l.folderShowFirst,
          value: Text(f == null ? l.folderShowFirstNothing : folderTitle(l, f)),
          onTap: () => unawaited(_choose(context)),
        ),
      ],
    );
  }

  Future<void> _choose(BuildContext context) async {
    final m = AppScope.read(context);
    final l = context.l;
    final choices = [
      for (final f in m.folderState.folders)
        if (f.id != FolderId.all && f.id != m.folderUndoing) f,
    ];
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(title: Text(l.folderShowFirst, style: XText.title)),
            ListTile(
              key: const Key('folders-main-none'),
              leading: Icon(m.mainFolder == null ? Icons.check_rounded : null, color: XColors.accent),
              title: Text(l.folderShowFirstNothing),
              onTap: () => Navigator.of(sheet).pop(''),
            ),
            for (final f in choices)
              ListTile(
                key: Key('folders-main-${f.id}'),
                leading: Icon(m.mainFolder == f.id ? Icons.check_rounded : null, color: XColors.accent),
                title: Text(folderTitle(l, f)),
                onTap: () => Navigator.of(sheet).pop(f.id),
              ),
            const SheetCancelTile(),
          ]),
        ),
      ),
    );
    if (picked == null) return;
    final err = await m.setMainFolder(picked.isEmpty ? null : picked);
    if (err != null && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(describeError(l, err))));
    }
  }
}
