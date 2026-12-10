// SPDX-License-Identifier: AGPL-3.0-only
// The phone's own copies of the documents it sent (D-220), so a tap on a sent PDF opens it in Quick Look after the
// send, after a restart, as on the receiving side. A computer sends from the person's own file, which stays where it
// is; a phone sends from a copy (the document picker's, the share inbox's, a signed copy from Quick Look), which goes
// once the daemon has read it. As WhatsApp and Signal keep a sent document in the app's container, the phone keeps it
// here: `<root>/<file id>/<name>`, inside the app's own folders (Application Support). A copy of ours is moved in
// (one rename on the same volume), anything else is copied when it is no larger than a staging copy would be.
// Photos, videos and voice messages are not kept here: they have their own (`SentPreviews`, `VoiceFolder`).

import 'dart:io';

import 'package:flutter/foundation.dart';

final class SentFiles {
  SentFiles(String root, {this.copyLimit = 64 << 20})
      : root = root.endsWith('/') && root.length > 1 ? root.substring(0, root.length - 1) : root;

  /// The phone's folder (set at the start; `null` on a computer, which keeps nothing).
  static SentFiles? instance;

  final String root;

  /// A file that is not ours is copied only up to this size (the staging copy's limit).
  final int copyLimit;

  /// A daemon's file ID: hex.
  static final _id = RegExp(r'^[0-9a-f]{16,128}$');

  /// Keep the file at [path] as sent file [fileId]; [owned]: a copy of ours, moved in rather than copied. Returns where
  /// it is now, or `null` when it was not kept (the source then stays where it was).
  String? keep(String fileId, String path, {required bool owned}) {
    if (!_id.hasMatch(fileId)) return null;
    final name = path.split('/').last;
    if (name.isEmpty || name == '.' || name == '..') return null;
    Directory? dir;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file) return null;
      if (!owned && File(path).lengthSync() > copyLimit) return null;
      dir = Directory('$root/$fileId')..createSync(recursive: true);
      final to = '${dir.path}/$name';
      if (owned) {
        try {
          File(path).renameSync(to);
        } on FileSystemException {
          File(path).copySync(to);
          File(path).deleteSync();
        }
      } else {
        File(path).copySync(to);
      }
      return to;
    } on FileSystemException catch (e) {
      debugPrint('sent files: not kept: ${e.osError?.errorCode}');
      return null;
    }
  }

  /// Where sent file [fileId] is kept, or `null`.
  String? pathOf(String fileId) {
    if (!_id.hasMatch(fileId)) return null;
    try {
      final files = Directory('$root/$fileId').listSync(followLinks: false).whereType<File>().toList();
      return files.length == 1 ? files.single.path : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Delete the copy of sent file [fileId] (its message was deleted).
  void drop(String fileId) {
    if (!_id.hasMatch(fileId)) return;
    try {
      Directory('$root/$fileId').deleteSync(recursive: true);
    } on FileSystemException {
      // Not kept, or already gone
    }
  }
}
