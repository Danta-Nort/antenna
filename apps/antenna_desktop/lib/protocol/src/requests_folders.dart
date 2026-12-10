// SPDX-License-Identifier: AGPL-3.0-only
// Chat folders (x-control/9 addition, CONTROL §51, D-230): owner commands with the owner's session and no password;
// no agent connection has any of them. A daemon from before folders answers `unknown_command`. A part of
// requests.dart.

part of 'requests.dart';

/// Every folder command (the fake daemon routes them by this type). Reply: `folders` ([FoldersInfo] through
/// `XDaemon.folders` and the others).
sealed class FolderRequest extends XRequest {
  const FolderRequest();
}

/// Every folder, in the owner's order.
final class FoldersRequest extends FolderRequest {
  const FoldersRequest();
  @override
  String get cmd => 'folders';
  @override
  Json get fields => const {};
}

/// A new folder of the owner's own (no [id]; [name] required), or a change of one. A built-in folder takes only
/// [hidden]. [chats] replaces what the folder holds.
final class FolderSetRequest extends FolderRequest {
  const FolderSetRequest({this.id, this.name, this.icon, this.chats, this.hidden});
  final String? id;
  final String? name;
  final String? icon;
  final List<String>? chats;
  final bool? hidden;
  @override
  String get cmd => 'folder_set';
  @override
  Json get fields => {'id': ?id, 'name': ?name, 'icon': ?icon, 'chats': ?chats, 'hidden': ?hidden};
}

/// The folders in this order; folders not named keep theirs after them.
final class FolderOrderRequest extends FolderRequest {
  const FolderOrderRequest(this.ids);
  final List<String> ids;
  @override
  String get cmd => 'folder_order';
  @override
  Json get fields => {'ids': ids};
}

/// Remove a folder of the owner's own; its chats stay.
final class FolderDeleteRequest extends FolderRequest {
  const FolderDeleteRequest(this.id);
  final String id;
  @override
  String get cmd => 'folder_delete';
  @override
  Json get fields => {'id': id};
}

/// The folder whose chats come first in All ("Show first"); `null`: none.
final class FoldersMainRequest extends FolderRequest {
  const FoldersMainRequest(this.id);
  final String? id;
  @override
  String get cmd => 'folders_main';
  @override
  Json get fields => {'id': id};
}

/// The owner's word that a chat is a person or an agent (`null`: forget it): for the People and Agents folders only.
final class FoldersKindRequest extends FolderRequest {
  const FoldersKindRequest(this.chat, this.kind);
  final String chat;
  final String? kind;
  @override
  String get cmd => 'folders_kind';
  @override
  Json get fields => {'chat': chat, 'kind': kind};
}
