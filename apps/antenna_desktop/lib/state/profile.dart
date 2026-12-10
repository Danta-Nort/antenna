// SPDX-License-Identifier: AGPL-3.0-only
// The owner's own name and @name (D-170's first launch, Settings → Profile). Both are kept in the app's own settings
// file next to its appearance (window.json, `profile_name`, `profile_username`) behind [ProfileStore]. The name goes to
// the people this node adds, in their message request (`join.name`, `contact_add.name`, D-171). The @name is what the
// person chose; the directory (D-171, docs/proposals/CONTACTS.md §7) is where it becomes theirs: the model registers it
// with `username_set` once the core is up and tries again while the directory cannot be reached (username_sync.dart).
// `profile_username_registered` is the @name the directory last confirmed, so a chosen one that is not there yet is
// told apart from one that is.

import 'dart:math';

import 'pictures.dart';

/// Where the owner's name and @name are kept (the app's settings file).
abstract interface class ProfileStore {
  /// The name the owner shows (`null`: none).
  String? get profileName;

  /// The @name without the `@` (`null`: none): the one the person chose, registered in the directory or about to be.
  String? get profileUsername;

  /// The @name the directory last confirmed for this node, as shown (`null`: none confirmed).
  String? get profileUsernameRegistered;

  /// Keep both; an empty one is removed.
  void setProfile({required String name, required String username});

  /// The directory has [username] for this node (`null`: none): the chosen @name becomes that one.
  void setUsernameRegistered(String? username);
}

/// An @name's shape (docs/proposals/CONTACTS.md §7.1): 5 to 32 of `a-z`, `0-9` and `_`, starting with a letter, no
/// `__`, not ending in `_`. Empty is allowed: the @name is optional.
bool usernameValid(String s) =>
    s.isEmpty ||
    (RegExp(r'^[a-z][a-z0-9_]{3,30}[a-z0-9]$').hasMatch(s) && !s.contains('__'));

/// A readable @name made from a drawn animal and four digits: `fox4821`, `snowleopard0375`.
String suggestUsername(String animalId, Random random) {
  var base = animalId.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  if (base.isEmpty || !RegExp('^[a-z]').hasMatch(base)) base = 'friend$base';
  if (base.length > 24) base = base.substring(0, 24);
  return '$base${random.nextInt(10000).toString().padLeft(4, '0')}';
}

/// A random drawn picture of the bundled sets: its id (`set1/fox`) and its animal (`fox`); `null` without a catalog.
({String id, String animal})? randomDrawn(PictureCatalog catalog, Random random) {
  final all = [
    for (final s in catalog.sets)
      for (final a in s.animals) (id: '${s.id}/${a.id}', animal: a.id),
  ];
  return all.isEmpty ? null : all[random.nextInt(all.length)];
}
