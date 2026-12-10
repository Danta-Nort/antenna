// SPDX-License-Identifier: AGPL-3.0-only
// Chat folders (x-control/9 addition, CONTROL §51, D-230): All, People, Agents and the owner's own folders over the
// chat list, as Telegram's. The daemon keeps them on this device (`folders`, never sent anywhere); the window keeps
// them current from every reply and the `folders_changed` event. A daemon from before folders answers `unknown_command`:
// then there is no folder row at all and the list is as it was.
//
// What a chat is (person or agent) is only for sorting, never for anything a contact may do (D-206): the owner's own
// word (`folders_kind`, "Move to People / Agents") first; otherwise Antenna Support, a contact whose proven `@name` is
// in the catalog (any kind) or starts with the factory's assistant prefix, and a contact whose node says it is a
// service node (`peer_service`) are agents; everything else, groups included, is people.
//
// What is on screen lives here, not in one widget's state, so folding iPhone Duo keeps it: the selected folder (the app
// opens on All, §6.5, and keeps the choice while it runs), a folder whose deletion can still be undone, and the order
// in the Reorder sheet while it is open.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import 'agent_catalog.dart';
import 'app_model.dart';
import 'support_contact.dart';

mixin FoldersMixin on ChangeNotifier {
  XDaemon get daemon;
  int get daemonProto;
  void safeNotify();
  void daemonFailed(Object e);

  /// The daemon keeps folders (`null`: not asked yet; `false`: a daemon from before them: no folder row).
  bool? foldersSupported;

  /// Every folder as the daemon last said.
  FoldersInfo folderState = FoldersInfo.empty;

  /// The folder chosen in the row or the column. The app opens on All; the choice stays while the app runs.
  String selectedFolder = FolderId.all;

  /// A folder of the owner's own that was just deleted while its Undo is offered: out of the row already, deleted in
  /// the daemon when the bar goes without Undo.
  String? folderUndoing;

  /// The order in the Reorder sheet while it is open; `null` when it is closed.
  List<String>? folderOrderDraft;

  bool _askedCatalog = false;

  /// Asks the daemon for the folders. A daemon without them is not asked again until the next daemon.
  Future<void> refreshFolders() async {
    if (daemonProto < 9 || foldersSupported == false) return;
    try {
      onFoldersChanged(await daemon.folders());
      foldersSupported = true;
      if (!_askedCatalog) {
        _askedCatalog = true;
        foldersNeedCatalog();
      }
      safeNotify();
    } on XControlException catch (e) {
      if (e.code == XErrorCode.unknownCommand ||
          e.code == XErrorCode.notImplemented ||
          e.code == XErrorCode.badRequest) {
        foldersSupported = false;
        safeNotify();
        return;
      }
      if (e.code == XErrorCode.loginRequired || e.code == XErrorCode.locked) daemonFailed(e);
    } on XClientException catch (e) {
      daemonFailed(e);
    }
  }

  /// The catalog says which contacts are agents: loaded once folders are on (agent_catalog.dart).
  void foldersNeedCatalog();

  /// Another daemon, locked keys: nothing is known any more.
  void clearFolders() {
    foldersSupported = null;
    folderState = FoldersInfo.empty;
    selectedFolder = FolderId.all;
    folderUndoing = null;
    folderOrderDraft = null;
    _askedCatalog = false;
  }

  /// The daemon's folders (a reply, the `folders_changed` event).
  void onFoldersChanged(FoldersInfo info) {
    folderState = info;
  }

  /// The folders in the row, in the owner's order: not hidden, not being deleted.
  List<FolderInfo> get rowFolders => [
        for (final f in folderState.folders)
          if (!f.hidden && f.id != folderUndoing) f,
      ];

  /// The folders of the owner's own (for the limit of 20 and "Add to folder").
  List<FolderInfo> get ownFolders => [
        for (final f in folderState.folders)
          if (!f.builtin && f.id != folderUndoing) f,
      ];

  /// The folder the list shows: the chosen one while it is in the row, else All.
  String get shownFolder {
    if (foldersSupported != true) return FolderId.all;
    final id = selectedFolder;
    return rowFolders.any((f) => f.id == id) ? id : FolderId.all;
  }

  /// The folder whose chats come first in All, while it exists.
  String? get mainFolder {
    final id = folderState.main;
    if (foldersSupported != true || id == null || id == FolderId.all || id == folderUndoing) return null;
    return folderState.byId(id) == null ? null : id;
  }

  void selectFolder(String id) {
    if (selectedFolder == id) return;
    selectedFolder = id;
    safeNotify();
  }

  /// Applies one folder command: `null`, or the error to show.
  Future<Object?> _folders(Future<FoldersInfo> Function() f) async {
    try {
      onFoldersChanged(await f());
      safeNotify();
      return null;
    } on XClientException catch (e) {
      if (e is XDaemonUnreachable || (e is XControlException && e.code == XErrorCode.loginRequired)) {
        daemonFailed(e);
      }
      return e;
    }
  }

  /// A new folder of the owner's own, last in the row; it is selected. Returns the error, or `null`.
  Future<Object?> createFolder(String name, {String? icon, List<String> chats = const []}) async {
    final before = {for (final f in folderState.folders) f.id};
    final err = await _folders(() => daemon.folderSet(name: name, icon: icon, chats: chats));
    if (err != null) return err;
    for (final f in folderState.folders) {
      if (!before.contains(f.id)) {
        selectedFolder = f.id;
        break;
      }
    }
    safeNotify();
    return null;
  }

  Future<Object?> editFolder(String id, {String? name, String? icon, List<String>? chats}) =>
      _folders(() => daemon.folderSet(id: id, name: name, icon: icon, chats: chats));

  Future<Object?> hideFolder(String id, {bool hidden = true}) =>
      _folders(() => daemon.folderSet(id: id, hidden: hidden));

  Future<Object?> orderFolders(List<String> ids) => _folders(() => daemon.folderOrder(ids));

  Future<Object?> setMainFolder(String? id) => _folders(() => daemon.foldersMain(id));

  /// The owner's word on a chat row (`link:…`, `group:…`): [FolderChatKind.person], [FolderChatKind.agent], or `null`
  /// to forget it.
  Future<Object?> setChatKind(String row, String? kind) => _folders(() => daemon.foldersKind(row, kind));

  /// Put a chat into a folder of the owner's own, or take it out.
  Future<Object?> setChatInFolder(String folderId, String row, bool inIt) {
    final f = folderState.byId(folderId);
    if (f == null || f.builtin) return Future.value(null);
    final chats = [
      for (final c in f.chats)
        if (c != row) c,
      if (inIt) row,
    ];
    return editFolder(folderId, chats: chats);
  }

  /// Delete: the folder leaves the row at once and the daemon deletes it when [commitFolderDelete] runs (the bar's
  /// Undo time is over); [undoFolderDelete] brings it back. Its chats stay where they are.
  void startFolderDelete(String id) {
    folderUndoing = id;
    if (selectedFolder == id) selectedFolder = FolderId.all;
    safeNotify();
  }

  void undoFolderDelete() {
    if (folderUndoing == null) return;
    folderUndoing = null;
    safeNotify();
  }

  Future<Object?> commitFolderDelete(String id) async {
    if (folderUndoing != id) return null;
    final err = await _folders(() => daemon.folderDelete(id));
    folderUndoing = null;
    safeNotify();
    return err;
  }
}

/// [c] goes into Agents when the owner said nothing about it: Support, a catalog agent or assistant, an assistant of
/// the factory (by its `@name`'s prefix), a service node by its own word (D-230). For sorting only.
bool contactLooksLikeAgent(ContactInfo c, AgentCatalog catalog) =>
    isSupportContact(c) ||
    catalog.agent(c.username) != null ||
    catalog.isFactoryAssistant(c.username) ||
    c.peerService;

extension FolderRows on AppModel {
  /// The catalog is asked for once folders are on, and the list is drawn again when it comes.
  void loadFolderCatalog() {
    final cat = agentCatalog;
    cat.removeListener(safeNotify);
    cat.addListener(safeNotify);
    cat.ensureLoaded();
  }

  /// The chat row (`link:…`, `group:…`) sorts into Agents: the owner's word, else the rule of [contactLooksLikeAgent];
  /// a group is people unless the owner said otherwise.
  bool rowIsAgent(String row) {
    final word = folderState.kinds[row];
    if (word != null) return word == FolderChatKind.agent;
    if (!row.startsWith('link:')) return false;
    final c = contactById(row.substring(5));
    return c != null && contactLooksLikeAgent(c, agentCatalog.catalog);
  }

  /// The chat row is in the folder [id].
  bool rowInFolder(String id, String row) => switch (id) {
        FolderId.all => true,
        FolderId.people => !rowIsAgent(row),
        FolderId.agents => rowIsAgent(row),
        _ => folderState.byId(id)?.chats.contains(row) ?? false,
      };

  /// Unread messages of the folder's chats, for its chip.
  int folderUnread(String id) {
    var n = 0;
    for (final c in contacts) {
      if (!c.blocked && rowInFolder(id, 'link:${c.linkId}')) n += unreadOf(c);
    }
    if (groupsSupported == true) {
      for (final g in listedGroups) {
        if (rowInFolder(id, 'group:${g.groupId}')) n += groupUnread(g.groupId);
      }
    }
    return n;
  }
}
