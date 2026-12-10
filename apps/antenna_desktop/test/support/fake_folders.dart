// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's chat folders (x-control/9 addition, CONTROL §51, D-230), with the daemon's rules: three built-in
// folders that are moved and hidden but never renamed or deleted, at most 20 of the owner's own with names of at most
// 24 characters and IDs never given twice, a chat in several folders, deleting a folder keeps its chats, "Show first"
// cleared with its folder, the owner's word on a chat. A fake without [FakeFolders.foldersEnabled] (a daemon from
// before folders, and every frame made before them) refuses every command as an unknown one.

import 'package:antenna_desktop/protocol/x_control.dart';

mixin FakeFolders {
  // From FakeDaemon.
  List<String> get calls;
  int get protoVersion;

  /// This daemon keeps folders (with `protoVersion` 9). Off by default, so the frames and tests made before folders
  /// keep their chat lists; folder tests turn it on.
  bool foldersEnabled = false;

  /// The folders in the owner's order (the built-in ones included).
  final List<FolderInfo> folderList = [
    for (final id in FolderId.builtins) FolderInfo(id: id, builtin: true),
  ];

  String? folderMain;

  /// The owner's words on chats (`folders_kind`).
  final Map<String, String> chatKinds = {};

  int _nextFolder = 1;

  /// The folder requests as the window sent them.
  final List<FolderRequest> folderRequests = [];

  FoldersInfo get foldersInfo => FoldersInfo(folders: List.of(folderList), main: folderMain, kinds: Map.of(chatKinds));

  UnknownReply _reply() => UnknownReply('folders', {'type': 'folders', ...foldersInfo.toJson()});

  int _index(String id) {
    final i = folderList.indexWhere((f) => f.id == id);
    if (i < 0) throw XControlException(XErrorCode.notFound, 'no folder $id');
    return i;
  }

  /// A folder of the owner's own, made by the test.
  String addFolder(String name, {List<String> chats = const [], String? icon}) {
    final id = 'f${_nextFolder++}';
    folderList.add(FolderInfo(id: id, name: name, icon: icon, chats: chats));
    return id;
  }

  Reply foldersCall(FolderRequest r) {
    if (protoVersion < 9 || !foldersEnabled) {
      throw XControlException(XErrorCode.unknownCommand, 'unknown command "${r.cmd}"');
    }
    folderRequests.add(r);
    switch (r) {
      case FoldersRequest():
        break;
      case FolderSetRequest(:final id, :final name, :final icon, :final chats, :final hidden):
        final n = name?.trim();
        if (n != null && (n.isEmpty || n.characters.length > maxFolderName)) {
          throw const XControlException(XErrorCode.badRequest, 'a name is 1–24 characters');
        }
        if (id == null) {
          if (n == null) throw const XControlException(XErrorCode.badRequest, 'a new folder needs a name');
          if (folderList.where((f) => !f.builtin).length >= maxFolders) {
            throw const XControlException(XErrorCode.forbidden, '20 folders at most');
          }
          folderList.add(FolderInfo(id: 'f${_nextFolder++}', name: n, icon: icon, chats: chats ?? const []));
          break;
        }
        final i = _index(id);
        final f = folderList[i];
        if (f.builtin && (n != null || icon != null || chats != null)) {
          throw const XControlException(XErrorCode.badRequest, 'a built-in folder is only moved or hidden');
        }
        folderList[i] = f.copyWith(name: n, icon: icon, hidden: hidden, chats: chats?.toSet().toList());
      case FolderOrderRequest(:final ids):
        for (final id in ids) {
          _index(id);
        }
        final rest = [for (final f in folderList) if (!ids.contains(f.id)) f];
        final named = [for (final id in ids) folderList[_index(id)]];
        folderList
          ..clear()
          ..addAll([...named, ...rest]);
      case FolderDeleteRequest(:final id):
        final i = _index(id);
        if (folderList[i].builtin) throw const XControlException(XErrorCode.badRequest, 'a built-in folder is hidden');
        folderList.removeAt(i);
        if (folderMain == id) folderMain = null;
      case FoldersMainRequest(:final id):
        if (id == FolderId.all) throw const XControlException(XErrorCode.badRequest, 'not All');
        if (id != null) _index(id);
        folderMain = id;
      case FoldersKindRequest(:final chat, :final kind):
        if (kind == null) {
          chatKinds.remove(chat);
        } else {
          chatKinds[chat] = kind;
        }
    }
    return _reply();
  }
}

extension on String {
  Iterable<int> get characters => runes;
}
