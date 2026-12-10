// SPDX-License-Identifier: AGPL-3.0-only
// The phone's call history (the Calls tab, as Signal's): incoming, outgoing and missed calls with their contact, time
// and kind. The core keeps no history of calls (`calls` lists only the calls it holds now, CONTROL §35), and the chats'
// history has no call items, so the app keeps it itself from the `call` events and the calls it makes: one entry per
// call, written when the call ends, in a file of the app's own (the phone sets [callLogPath]; nothing is kept without
// it). An entry holds the link, not the name: the name shown is the contact's current one. On an iPhone the file is in
// a folder closed while the phone is locked (D-164 as amended 2026-12-07): a run that starts locked cannot read it,
// so it keeps that run's calls in memory and writes nothing over the file until it can read it.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// One finished call.
@immutable
class CallLogEntry {
  const CallLogEntry({
    required this.id,
    required this.linkId,
    required this.outgoing,
    required this.video,
    required this.atMs,
    required this.answered,
    this.reason,
    this.durationMs,
  });

  factory CallLogEntry.fromJson(Map<String, Object?> j) => CallLogEntry(
        id: j['id']! as String,
        linkId: j['link_id']! as String,
        outgoing: j['outgoing'] == true,
        video: j['video'] == true,
        atMs: (j['at_ms']! as num).toInt(),
        answered: j['answered'] == true,
        reason: j['reason'] as String?,
        durationMs: (j['duration_ms'] as num?)?.toInt(),
      );

  /// The daemon's call id, or a local one for a call that never reached it.
  final String id;
  final String linkId;
  final bool outgoing;
  final bool video;

  /// When the call started.
  final int atMs;

  /// The call was connected (both sides talked).
  final bool answered;

  /// How it ended (`ended`, `declined`, `busy`, `no_answer`, `canceled`, `failed`, or the app's own).
  final String? reason;

  /// How long it was connected; `null` when it never was or this side does not know (an older entry).
  final int? durationMs;

  /// An incoming call nobody here answered.
  bool get missed => !outgoing && !answered;

  Map<String, Object?> toJson() => {
        'id': id,
        'link_id': linkId,
        'outgoing': outgoing,
        'video': video,
        'at_ms': atMs,
        'answered': answered,
        if (reason != null) 'reason': reason,
        if (durationMs != null) 'duration_ms': durationMs,
      };
}

/// The folder of the phone's call history, which the iPhone closes while it is locked (`AntennaPlatform.swift`
/// protects it): the call history is history, as the chats' is (D-164 as amended 2026-12-07).
const callLogFolder = 'call-history';

/// Where the phone keeps its call history, under the app's own folder [appFolder].
String phoneCallLogPath(String appFolder) => '$appFolder/$callLogFolder/call_log.json';

mixin CallLogMixin on ChangeNotifier {
  void safeNotify();

  /// Where the history is kept; `null` (a computer, a test): in memory only.
  String? callLogPath;

  /// Where an earlier build kept it: moved into [callLogPath] once, then removed.
  String? callLogFormerPath;

  /// The most calls kept.
  static const callLogMax = 200;

  final List<CallLogEntry> _callLog = [];
  bool _callLogLoaded = false;

  /// Finished calls, the newest first.
  List<CallLogEntry> get callLog {
    _loadCallLog();
    return List.unmodifiable(_callLog);
  }

  /// A call ended: kept once per call id (the app's own end and the daemon's event may both report it).
  void recordCall(CallLogEntry e) {
    _loadCallLog();
    _mergeCall(e);
    _saveCallLog();
    safeNotify();
  }

  void _mergeCall(CallLogEntry e) {
    final i = _callLog.indexWhere((x) => x.id == e.id);
    if (i >= 0) {
      // A later report knows more: answered stays answered
      final old = _callLog[i];
      _callLog[i] = CallLogEntry(
          id: e.id,
          linkId: old.linkId,
          outgoing: old.outgoing,
          video: old.video,
          atMs: old.atMs,
          answered: old.answered || e.answered,
          reason: old.reason ?? e.reason,
          durationMs: old.durationMs ?? e.durationMs);
    } else {
      _callLog.insert(0, e);
      _callLog.sort((a, b) => b.atMs.compareTo(a.atMs));
      if (_callLog.length > callLogMax) _callLog.removeRange(callLogMax, _callLog.length);
    }
  }

  /// The finished calls with one contact, the oldest first (the chat shows each as a line, as messengers do).
  List<CallLogEntry> callsWith(String linkId) => [
        for (final e in callLog.reversed)
          if (e.linkId == linkId) e,
      ];

  /// Removes one entry (a swipe in the Calls tab).
  void forgetCall(String id) {
    _loadCallLog();
    _callLog.removeWhere((x) => x.id == id);
    _saveCallLog();
    safeNotify();
  }

  /// Reads the file once it can: a file that exists but cannot be read now (a locked iPhone) is tried again at the
  /// next use, and the calls recorded meanwhile join it then.
  void _loadCallLog() {
    if (_callLogLoaded) return;
    final path = callLogPath;
    if (path == null) {
      _callLogLoaded = true;
      return;
    }
    final kept = _readCallLog(path);
    if (kept == null) return;
    final former = callLogFormerPath;
    final moved = former == null ? const <CallLogEntry>[] : _readCallLog(former);
    if (moved == null) return;
    _callLogLoaded = true;
    final meanwhile = List.of(_callLog);
    _callLog.clear();
    for (final e in [...kept, ...moved, ...meanwhile]) {
      _mergeCall(e);
    }
    if (former != null && File(former).existsSync()) {
      // Moved: the history is in the closed folder now, and the plain copy goes
      if (_saveCallLog()) {
        try {
          File(former).deleteSync();
        } on FileSystemException catch (e) {
          debugPrint('call_log.json: ${e.runtimeType}');
        }
      }
    } else if (meanwhile.isNotEmpty) {
      _saveCallLog();
    }
  }

  /// The entries in [path]: none when there is no file or it is broken; `null` when it is there but cannot be read
  /// now.
  static List<CallLogEntry>? _readCallLog(String path) {
    final String text;
    try {
      text = File(path).readAsStringSync();
    } on PathNotFoundException {
      return const [];
    } on FileSystemException catch (e) {
      debugPrint('call_log.json: not readable now (${e.osError?.errorCode})');
      return null;
    }
    final out = <CallLogEntry>[];
    try {
      final j = json.decode(text);
      if (j is List) {
        for (final e in j) {
          if (e is Map<String, Object?>) out.add(CallLogEntry.fromJson(e));
        }
      }
    } on Object {
      // A broken file: the history starts empty
    }
    return out;
  }

  /// Writes the history; never before the file was read, so a run that could not read it never replaces it.
  bool _saveCallLog() {
    final path = callLogPath;
    if (path == null || !_callLogLoaded) return false;
    try {
      final f = File(path);
      f.parent.createSync(recursive: true);
      final tmp = File('$path.tmp')..writeAsStringSync(json.encode([for (final e in _callLog) e.toJson()]));
      tmp.renameSync(path);
      return true;
    } on Object catch (e) {
      debugPrint('call_log.json: ${e.runtimeType}');
      return false;
    }
  }
}
