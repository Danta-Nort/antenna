// SPDX-License-Identifier: AGPL-3.0-only
// The built-in "Antenna Support" chat (D-180; experimental): every person has it from the first run, and those who
// installed the app earlier get it with the update, without doing anything. Once the core is up and speaks
// x-control/9, the model sends `contact_add` with the reserved name `antenna_support`: the core pairs with the address
// pinned in the build (no directory, no password, a fixed level that keeps the person's address hidden) and answers
// with what it has when Support is already there, so this runs at every unlock. The name the Support team sees is the
// profile's name with the platform, the app's version and language, so a report says which build it came from.
//
// The chat itself is an ordinary contact (text, photos and screenshots through the normal paths); the list shows it
// first with its own picture and line, and it can be muted or archived like any chat but not deleted.

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../protocol/x_control.dart';
import '../version.dart';
import 'contact_requests.dart';
import 'profile.dart';

/// The Support contact's reserved `@name` (antenna_proto::directory::SUPPORT_NAME).
const supportUsername = 'antenna_support';

/// The label a new Support contact gets (the core's `SUPPORT_LABEL`).
const supportLabel = 'Antenna Support';

/// [c] is the built-in Support contact: added by its reserved name, which nobody can publish in the directory.
bool isSupportContact(ContactInfo c) => c.username?.toLowerCase() == supportUsername;

/// A pending contact that is Support (not paired yet: the core keeps trying).
bool isSupportPending(PendingInfo p) => p.contact == supportLabel;

/// What the Support team sees as the person's name: their name, then the platform, the version and the language.
/// At most 64 bytes reach the core; the name is cut first.
String supportRequestName(String? name, {String? platform, String? language}) {
  final os = platform ?? (kIsWeb ? 'web' : Platform.operatingSystem);
  final lang = language ?? PlatformDispatcher.instance.locale.languageCode;
  final commit = appCommit.length > 8 ? appCommit.substring(0, 8) : appCommit;
  final tail = ' · $os $appVersion ($commit) · $lang';
  var who = (name ?? '').trim().replaceAll(RegExp(r'[\u0000-\u001f·]'), ' ');
  if (who.isEmpty) who = '?';
  // UTF-8 bytes, not characters: a name in Cyrillic takes two a letter
  while (who.isNotEmpty && _utf8Len(who + tail) > 64) {
    who = who.substring(0, who.length - 1);
  }
  return '$who$tail';
}

int _utf8Len(String s) {
  var n = 0;
  for (final r in s.runes) {
    n += r < 0x80 ? 1 : (r < 0x800 ? 2 : (r < 0x10000 ? 3 : 4));
  }
  return n;
}

mixin SupportContactMixin on ContactRequestsMixin {
  /// Where the profile's name is kept (the username sync's store).
  ProfileStore? get profileStore;

  /// The contacts the model shows.
  List<ContactInfo> get contacts;

  /// The Support contact, once it is paired.
  ContactInfo? get supportContact {
    for (final c in contacts) {
      if (isSupportContact(c)) return c;
    }
    return null;
  }

  Future<void>? _supportRun;

  /// Make sure Support is there (after every unlock and return): once per run, quietly; a core without Support in its
  /// build answers `not_found` and nothing is shown.
  Future<void> ensureSupport() => _supportRun ??= _ensureSupport().whenComplete(() => _supportRun = null);

  /// Support is there and accepted: what waits for it may go (the error reports, D-183).
  Future<void> supportReady() async {}

  Future<void> _ensureSupport() async {
    if (contactsSupported && supportContact != null) {
      await supportReady();
      return;
    }
    if (!contactsSupported) return;
    if (pendingContacts.any(isSupportPending)) return;
    try {
      await daemon.contactAdd(supportUsername,
          trust: 2, password: '', label: supportLabel, name: supportRequestName(profileStore?.profileName));
      await refreshContacts();
    } on XClientException catch (e) {
      // Only the kind: nothing of the person's goes into the log
      debugPrint('support: ${e.runtimeType}');
    }
  }
}
