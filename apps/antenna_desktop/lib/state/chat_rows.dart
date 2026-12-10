// SPDX-License-Identifier: AGPL-3.0-only
// The phone's chat list rows, as Signal's (the owner, 2026-12-01): a person's chat can be pinned to the top, archived
// out of the list and marked unread. The core has these only for a contact's agent chats (pin is this window's own
// order, archive is `chat_set {archived}` and refuses the person chat, which is the contact itself), and it has no
// "mark unread" at all, so for the person chats and the groups they are this phone's own display choices, kept in a
// file next to the app's settings (the phone sets [chatRowsPath]) and never sent. Read and mute are the core's own
// (`mark_read`, `chat_set {notify}`).
//
// An archived chat stays archived when a message comes (Signal's "keep muted chats archived" without the mute): the
// archive row says how many of them have unread messages. Opening a chat ends its "marked unread".

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// A row of the list: a person chat (`link:<id>`) or a group (`group:<id>`).
String personRowId(String linkId) => 'link:$linkId';
String groupRowId(String groupId) => 'group:$groupId';

mixin ChatRowsMixin on ChangeNotifier {
  void safeNotify();

  /// Where the choices are kept; `null` (a computer, a test): in memory only.
  String? chatRowsPath;

  final List<String> _pinned = [];
  final Set<String> _archived = {};
  final Set<String> _markedUnread = {};
  final Set<String> _hidden = {};
  bool _rowsLoaded = false;

  /// Pinned rows, the latest pinned first.
  List<String> get pinnedRows {
    _loadRows();
    return List.unmodifiable(_pinned);
  }

  bool isRowPinned(String row) {
    _loadRows();
    return _pinned.contains(row);
  }

  bool isRowArchived(String row) {
    _loadRows();
    return _archived.contains(row);
  }

  /// Marked unread by the owner (shown with a dot until the chat is opened).
  bool isRowMarkedUnread(String row) {
    _loadRows();
    return _markedUnread.contains(row);
  }

  void setRowPinned(String row, bool pinned) {
    _loadRows();
    _pinned.remove(row);
    if (pinned) _pinned.insert(0, row);
    _changed();
  }

  void setRowArchived(String row, bool archived) {
    _loadRows();
    if (archived) {
      _archived.add(row);
      // An archived chat leaves the top: Signal unpins it too
      _pinned.remove(row);
    } else {
      _archived.remove(row);
    }
    _changed();
  }

  void setRowMarkedUnread(String row, bool marked) {
    _loadRows();
    if (marked ? !_markedUnread.add(row) : !_markedUnread.remove(row)) return;
    _changed();
  }

  /// A group deleted from the list (the core keeps a group one has left; the phone hides it).
  bool isRowHidden(String row) {
    _loadRows();
    return _hidden.contains(row);
  }

  void hideRow(String row) {
    _loadRows();
    _pinned.remove(row);
    _archived.remove(row);
    _markedUnread.remove(row);
    if (_hidden.add(row)) _changed();
  }

  /// The chat was opened: its "marked unread" ends.
  void rowOpened(String row) {
    _loadRows();
    if (_markedUnread.remove(row)) _changed();
  }

  /// The contact or group is gone: its choices go too.
  void forgetRow(String row) {
    _loadRows();
    final had = _pinned.remove(row) | _archived.remove(row) | _markedUnread.remove(row);
    if (had) _changed();
  }

  void _changed() {
    _saveRows();
    safeNotify();
  }

  void _loadRows() {
    if (_rowsLoaded) return;
    _rowsLoaded = true;
    final path = chatRowsPath;
    if (path == null) return;
    try {
      final j = json.decode(File(path).readAsStringSync());
      if (j is Map) {
        List<String> strings(Object? v) => v is List ? [for (final x in v) if (x is String) x] : const [];
        _pinned.addAll(strings(j['pinned']));
        _archived.addAll(strings(j['archived']));
        _markedUnread.addAll(strings(j['unread']));
        _hidden.addAll(strings(j['hidden']));
      }
    } on Object {
      // No file yet, or a broken one: nothing pinned, archived or marked
    }
  }

  void _saveRows() {
    final path = chatRowsPath;
    if (path == null) return;
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      final tmp = File('$path.tmp')
        ..writeAsStringSync(
            json.encode({
          'pinned': _pinned,
          'archived': _archived.toList(),
          'unread': _markedUnread.toList(),
          'hidden': _hidden.toList(),
        }));
      tmp.renameSync(path);
    } on Object catch (e) {
      debugPrint('chat_rows.json: ${e.runtimeType}');
    }
  }
}
