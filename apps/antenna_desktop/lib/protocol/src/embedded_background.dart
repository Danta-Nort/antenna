// SPDX-License-Identifier: AGPL-3.0-only
// One background read of a locked node's mailboxes on a phone whose OS runs the app's own process for it (Android,
// D-168): the core's extension path (D-164, `antenna_core::extension`, exported as `antenna_nse_run`), which on the
// iPhone runs in the Notification Service Extension. The app's core gives the data folder up (`antenna_mobile_park`:
// a locked node has nothing to close, only the folder's lock), one run reads the mailboxes, spools and acknowledges
// the blobs, decrypts and commits the texts under the folder's lock with the device slot, and says who wrote what;
// then the core takes the folder back (`antenna_mobile_resume`). One writer at a time, as on the iPhone. The calls
// block (the run up to its deadline), so they run in an isolate of their own, which binds the same library.
// Pure Dart (dart:ffi), no Flutter.

import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// One message the run described (D-164): the contact's name, and the text or the kind of file, as far as the owner's
/// choice and the contact's trust level (3 and above) allow; `null` fields mean the generic words.
final class BackgroundNotice {
  const BackgroundNotice(
      {this.title,
      this.kind,
      this.text,
      this.thread,
      this.group,
      this.agent,
      this.name,
      this.durationMs,
      this.videoNote = false,
      this.id,
      this.video = false});

  /// The contact's name; `null`: the generic title.
  final String? title;

  /// `text`, `photo`, `video`, `voice`, `file`, `request`, `message_request`, `wake`, `sos`, `ok`, `call`,
  /// `missed_call`; `null`: the generic text.
  final String? kind;

  /// The message, for `text`.
  final String? text;

  /// Groups one contact's notifications (opaque, not the link).
  final String? thread;

  /// The group the message was written in (its name); `null`: a person's chat.
  final String? group;

  /// The contact's agent that wrote it (its name); `null`: the person.
  final String? agent;

  /// A file's name, for `file`.
  final String? name;

  /// A voice message's length, for `voice`, or a video message's, when known.
  final int? durationMs;

  /// A `video` that is a video message (D-213, the core's `video_note` mark): its words are "Video message".
  final bool videoNote;

  /// For `call` and `missed_call`: the call (32 hex, D-178); for a `ring` wake its message. `null` from an older core.
  final String? id;

  /// For `call` and `missed_call`: a video call.
  final bool video;
}

/// What a run did: `done`, `busy` (the folder was held) or `locked` (no device slot, or it did not open).
final class BackgroundReport {
  const BackgroundReport({required this.outcome, this.fetched = 0, this.left = 0, this.notices = const []});

  final String outcome;
  final int fetched;
  final int left;
  final List<BackgroundNotice> notices;

  /// The core's report (`{outcome, fetched, left, notices: [{title, kind, text, thread}]}`); `null` when it is not one.
  static BackgroundReport? parse(String json) {
    final Object? j;
    try {
      j = jsonDecode(json);
    } on FormatException {
      return null;
    }
    if (j is! Map || j['outcome'] is! String) return null;
    String? s(Map<Object?, Object?> m, String k) => m[k] is String ? m[k]! as String : null;
    final list = j['notices'];
    return BackgroundReport(
      outcome: j['outcome']! as String,
      fetched: j['fetched'] is int ? j['fetched']! as int : 0,
      left: j['left'] is int ? j['left']! as int : 0,
      notices: [
        if (list is List)
          for (final n in list)
            if (n is Map)
              BackgroundNotice(
                title: s(n, 'title'),
                kind: s(n, 'kind'),
                text: s(n, 'text'),
                thread: s(n, 'thread'),
                group: s(n, 'group'),
                agent: s(n, 'agent'),
                name: s(n, 'name'),
                durationMs: n['duration_ms'] is int ? n['duration_ms']! as int : null,
                videoNote: n['video_note'] == true,
                id: s(n, 'id'),
                video: n['video'] == true,
              ),
      ],
    );
  }
}

typedef _NseC = Int64 Function(Pointer<Utf8>, Pointer<Uint8>, Int64, Int32, Int64, Pointer<Pointer<Uint8>>);
typedef _NseD = int Function(Pointer<Utf8>, Pointer<Uint8>, int, int, int, Pointer<Pointer<Uint8>>);

/// Runs the extension path once over [dataDir] with [deviceKey] (32 bytes), [preview] the owner's choice (0 name and
/// message, 1 name only, 2 nothing) and at most [deadlineMs] of work, in an isolate that binds [library] (the app's
/// core: `libantenna_mobile.so`). `null` when the core could not run it.
Future<BackgroundReport?> runBackgroundRead({
  required String library,
  required String dataDir,
  required Uint8List deviceKey,
  required int preview,
  int deadlineMs = 20000,
}) =>
    Isolate.run(() => _run(library, dataDir, deviceKey, preview, deadlineMs));

BackgroundReport? _run(String library, String dataDir, Uint8List deviceKey, int preview, int deadlineMs) {
  final lib = DynamicLibrary.open(library);
  final park = lib.lookupFunction<Int32 Function(), int Function()>('antenna_mobile_park');
  final resume = lib.lookupFunction<Int32 Function(), int Function()>('antenna_mobile_resume');
  final nse = lib.lookupFunction<_NseC, _NseD>('antenna_nse_run');
  final free = lib.lookupFunction<Void Function(Pointer<Uint8>, Int64), void Function(Pointer<Uint8>, int)>(
      'antenna_mobile_free');
  // 1 would mean the node was unlocked and is parked now: the caller reads unlocked nodes itself, but the run is
  // still right then, and resume opens it again.
  if (park() < 0) return null;
  final dir = dataDir.toNativeUtf8();
  final key = malloc<Uint8>(deviceKey.length);
  final out = malloc<Pointer<Uint8>>();
  try {
    key.asTypedList(deviceKey.length).setRange(0, deviceKey.length, deviceKey);
    final n = nse(dir, key, deviceKey.length, preview, deadlineMs, out);
    if (n <= 0) return null;
    final bytes = Uint8List.fromList(out.value.asTypedList(n));
    free(out.value, n);
    return BackgroundReport.parse(utf8.decode(bytes, allowMalformed: true));
  } finally {
    key.asTypedList(deviceKey.length).fillRange(0, deviceKey.length, 0);
    malloc
      ..free(dir)
      ..free(key)
      ..free(out);
    resume();
  }
}
