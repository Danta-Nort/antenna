// SPDX-License-Identifier: AGPL-3.0-only
// Where the person's own file behind each file this computer sent is, kept across restarts. A computer sends from the
// person's file, which stays where it is; the window remembered its path only for the session, so after a restart a
// video it sent fell to the file's row (its bubble draws a video only from a file on this device) and Open and Show in
// Finder had nothing to open. The daemon keeps no such path. Here each is one small file, `<root>/<file id>`, holding
// the path: written once at the send (a new file, then renamed), read once per file after a restart, removed with its
// message. A phone keeps nothing here: it sends the app's own copies and keeps what it needs of them itself
// (`SentFiles`, `SentPreviews`, `VoiceFolder`). Only the path is kept, never the file; nothing here is logged.

import 'dart:io';

import 'package:flutter/foundation.dart';

import 'outgoing_staging.dart' show isPhoneOs;

final class SentOrigins {
  SentOrigins(String root) : root = root.endsWith('/') && root.length > 1 ? root.substring(0, root.length - 1) : root;

  /// The computer's folder (replaced in tests; `null` on a phone and without a home directory).
  static SentOrigins? instance = SentOrigins.forEnv(Platform.environment);

  static SentOrigins? forEnv(Map<String, String> env, {bool? macos, bool? phone}) {
    if (phone ?? isPhoneOs) return null;
    final home = env['HOME'] ?? '';
    if (home.isEmpty) return null;
    if (macos ?? Platform.isMacOS) return SentOrigins('$home/Library/Application Support/Antenna/sent-origins');
    // Kept data, not a cache: XDG's data folder
    final xdg = env['XDG_DATA_HOME'];
    final base = (xdg != null && xdg.startsWith('/')) ? xdg : '$home/.local/share';
    return SentOrigins('$base/antenna/sent-origins');
  }

  final String root;

  /// A daemon's file ID: hex. Anything else never becomes a path.
  static final _id = RegExp(r'^[0-9a-f]{16,128}$');

  /// Remember that sent file [fileId] is the person's file at [path] (absolute).
  void remember(String fileId, String path) {
    if (!_id.hasMatch(fileId) || !path.startsWith('/') || path.contains('\n')) return;
    try {
      Directory(root).createSync(recursive: true);
      final to = File('$root/$fileId');
      if (to.existsSync() && to.readAsStringSync() == path) return;
      final part = File('$root/$fileId.part')..writeAsStringSync(path, flush: true);
      part.renameSync(to.path);
    } on FileSystemException catch (e) {
      debugPrint('sent origins: not kept: ${e.osError?.errorCode}');
    }
  }

  /// Where the person's file behind sent file [fileId] was, or `null` (not sent from here, or forgotten). Whether it is
  /// still there is the caller's question.
  String? pathOf(String fileId) {
    if (!_id.hasMatch(fileId)) return null;
    try {
      final p = File('$root/$fileId').readAsStringSync();
      return p.startsWith('/') ? p : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Forget sent file [fileId] (its message was deleted, or its chat): the record only, never the person's file.
  void forget(String fileId) {
    if (!_id.hasMatch(fileId)) return;
    try {
      File('$root/$fileId').deleteSync();
    } on FileSystemException {
      // Never kept, or already gone
    }
  }
}
