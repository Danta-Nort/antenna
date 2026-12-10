// SPDX-License-Identifier: AGPL-3.0-only
// Chat folders (x-control/9 addition, CONTROL §51, D-230) on any [XDaemon]: the socket client, the phone's embedded
// core and the test daemons share it. The reply and the `folders_changed` event are read here from their JSON (a type
// older clients do not know). Folders are kept by the daemon on this device only and never sent.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

/// The built-in folders (`antenna_proto::control::BUILTIN_FOLDERS`).
abstract final class FolderId {
  static const all = 'all';
  static const people = 'people';
  static const agents = 'agents';
  static const builtins = [all, people, agents];
}

/// The owner's word on a chat for People and Agents.
abstract final class FolderChatKind {
  static const person = 'person';
  static const agent = 'agent';
}

/// The most folders of the owner's own, and the longest name (characters).
const maxFolders = 20;
const maxFolderName = 24;

/// One folder. [chats] are row IDs (`link:<id>`, `group:<id>`) that still exist on the node.
final class FolderInfo {
  const FolderInfo({
    required this.id,
    this.builtin = false,
    this.name,
    this.icon,
    this.hidden = false,
    this.chats = const [],
  });

  factory FolderInfo.fromJson(Map<String, Object?> j) => FolderInfo(
        id: '${j['id'] ?? ''}',
        builtin: j['builtin'] == true,
        name: j['name'] is String ? j['name'] as String : null,
        icon: j['icon'] is String ? j['icon'] as String : null,
        hidden: j['hidden'] == true,
        chats: [
          if (j['chats'] case final List<Object?> l)
            for (final c in l)
              if (c is String) c,
        ],
      );

  final String id;
  final bool builtin;
  final String? name;
  final String? icon;
  final bool hidden;
  final List<String> chats;

  FolderInfo copyWith({String? name, String? icon, bool? hidden, List<String>? chats}) => FolderInfo(
        id: id,
        builtin: builtin,
        name: name ?? this.name,
        icon: icon ?? this.icon,
        hidden: hidden ?? this.hidden,
        chats: chats ?? this.chats,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        if (builtin) 'builtin': true,
        'name': ?name,
        'icon': ?icon,
        if (hidden) 'hidden': true,
        if (chats.isNotEmpty) 'chats': chats,
      };
}

/// Every folder in the owner's order, the one shown first in All, and the owner's words on chats.
final class FoldersInfo {
  const FoldersInfo({this.folders = const [], this.main, this.kinds = const {}});

  factory FoldersInfo.fromJson(Map<String, Object?> j) => FoldersInfo(
        folders: [
          if (j['folders'] case final List<Object?> l)
            for (final f in l)
              if (f is Map) FolderInfo.fromJson({for (final e in f.entries) '${e.key}': e.value}),
        ],
        main: j['main'] is String ? j['main'] as String : null,
        kinds: {
          if (j['kinds'] case final List<Object?> l)
            for (final k in l)
              if (k case {'chat': final String chat, 'kind': final String kind}) chat: kind,
        },
      );

  /// Every built-in folder, in their first order: what a node with no folder of its own shows.
  static const empty = FoldersInfo(folders: [
    FolderInfo(id: FolderId.all, builtin: true),
    FolderInfo(id: FolderId.people, builtin: true),
    FolderInfo(id: FolderId.agents, builtin: true),
  ]);

  final List<FolderInfo> folders;
  final String? main;

  /// Chat row ID → `person` or `agent`.
  final Map<String, String> kinds;

  FolderInfo? byId(String id) {
    for (final f in folders) {
      if (f.id == id) return f;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'folders': [for (final f in folders) f.toJson()],
        'main': ?main,
        if (kinds.isNotEmpty) 'kinds': [for (final e in kinds.entries) {'chat': e.key, 'kind': e.value}],
      };
}

/// The `folders_changed` event's body, when [e] is that event.
FoldersInfo? foldersChangedOf(XEvent e) =>
    e is UnknownEvent && e.kind == 'folders_changed' ? FoldersInfo.fromJson(e.raw) : null;

extension FolderCommands on XDaemon {
  Future<FoldersInfo> _folders(FolderRequest r) async {
    final reply = await call(r);
    if (reply is! UnknownReply || reply.type != 'folders') {
      throw XProtocolException('expected folders, got ${reply.runtimeType}');
    }
    return FoldersInfo.fromJson(reply.raw);
  }

  Future<FoldersInfo> folders() => _folders(const FoldersRequest());

  Future<FoldersInfo> folderSet({String? id, String? name, String? icon, List<String>? chats, bool? hidden}) =>
      _folders(FolderSetRequest(id: id, name: name, icon: icon, chats: chats, hidden: hidden));

  Future<FoldersInfo> folderOrder(List<String> ids) => _folders(FolderOrderRequest(ids));

  Future<FoldersInfo> folderDelete(String id) => _folders(FolderDeleteRequest(id));

  Future<FoldersInfo> foldersMain(String? id) => _folders(FoldersMainRequest(id));

  Future<FoldersInfo> foldersKind(String chat, String? kind) => _folders(FoldersKindRequest(chat, kind));
}
