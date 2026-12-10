// SPDX-License-Identifier: AGPL-3.0-only
// The core's record of the files this node sent (x-control/9, D-222, CONTROL §14 "Sent files") on any [XDaemon]: a
// typed call over `call`, so the socket client, the phone's embedded core and the test daemons share one
// implementation.

import 'daemon.dart';
import 'errors.dart';
import 'models.dart';
import 'requests.dart';

extension SentFilesCommands on XDaemon {
  /// The files this node sent (of [contact] only, when given), oldest first, each with what it is
  /// ([FileInfo.mediaKind]), its length, waveform and poster ([FileInfo.media]) and how far it got
  /// ([FileInfo.state]).
  Future<List<FileInfo>> filesSent({String? contact}) async {
    final r = await call(FilesSentRequest(contact: contact));
    if (r is FilesReply) return r.files;
    throw XProtocolException('expected files, got ${r.runtimeType}');
  }
}
