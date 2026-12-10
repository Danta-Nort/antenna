// SPDX-License-Identifier: AGPL-3.0-only
// The owner's Note to Self commands (x-control/9 additions, CONTROL §46) on any [XDaemon]: typed calls over `call`, so
// the socket client and the test daemons share one implementation.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

T _as<T extends Reply>(Reply r) {
  if (r is T) return r;
  throw XProtocolException('expected ${T.toString()}, got ${r.runtimeType}');
}

extension NoteCommands on XDaemon {
  Future<NotesReply> notes({String? query, int? before, int? limit}) async =>
      _as<NotesReply>(await call(NotesRequest(query: query, before: before, limit: limit)));

  Future<NoteInfo> noteAdd(String text, {String? replyTo}) async =>
      _as<NoteReply>(await call(NoteAddRequest(text, replyTo: replyTo))).note;

  Future<NoteInfo> noteEdit(String id, {String? text, String? replyTo}) async =>
      _as<NoteReply>(await call(NoteEditRequest(id, text: text, replyTo: replyTo))).note;

  Future<NoteInfo> noteFile(String path, {String? name}) async =>
      _as<NoteReply>(await call(NoteFileRequest(path, name: name))).note;

  Future<NoteInfo> noteDelete(String id) async => _as<NoteReply>(await call(NoteDeleteRequest(id))).note;
}
