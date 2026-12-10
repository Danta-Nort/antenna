// SPDX-License-Identifier: AGPL-3.0-only
// Who answers on the daemon's control socket, checked before the window sends anything there (D-UI-1 as amended
// 2026-12-07): the hello, then a password or a Touch ID proof. The daemon checks its clients by their process
// credentials (D-28); the window checks the daemon the same way, in reverse: the process at the other end must run as
// this user. A socket path from the environment (`ANTENNA_SOCKET`) can point into a folder another user writes to;
// a socket whose peer runs as someone else, or whose peer cannot be read, gets nothing (could not verify = refuse).
// A program of the same user is not told apart here (CONTROL §11 item 1). Pure Dart (dart:io, dart:ffi), no Flutter.

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// The process at the other end of a unix socket, as the kernel reports it.
final class SocketPeer {
  const SocketPeer({required this.uid, this.pid});

  /// Its user ID.
  final int uid;

  /// Its process ID, when the system says it.
  final int? pid;
}

/// The peer of [socket]: Linux `SO_PEERCRED`, macOS `LOCAL_PEERCRED` and `LOCAL_PEERPID`. `null` when the system does
/// not say (another OS, a socket that is not a unix socket, an error).
SocketPeer? socketPeer(Socket socket, {String? os}) {
  final system = os ?? Platform.operatingSystem;
  try {
    if (system == 'linux' || system == 'android') {
      // SOL_SOCKET = 1, SO_PEERCRED = 17: struct ucred { pid_t pid; uid_t uid; gid_t gid; }
      final d = ByteData.sublistView(socket.getRawOption(RawSocketOption(1, 17, Uint8List(12))));
      return SocketPeer(pid: d.getInt32(0, Endian.host), uid: d.getUint32(4, Endian.host));
    }
    if (system == 'macos' || system == 'ios') {
      // SOL_LOCAL = 0, LOCAL_PEERCRED = 1: struct xucred { u_int cr_version; uid_t cr_uid; short cr_ngroups;
      // gid_t cr_groups[16]; }, version XUCRED_VERSION (0)
      final d = ByteData.sublistView(socket.getRawOption(RawSocketOption(0, 1, Uint8List(76))));
      if (d.getUint32(0, Endian.host) != 0) return null;
      // LOCAL_PEERPID = 2: pid_t
      final p = ByteData.sublistView(socket.getRawOption(RawSocketOption(0, 2, Uint8List(4))));
      return SocketPeer(uid: d.getUint32(4, Endian.host), pid: p.getInt32(0, Endian.host));
    }
  } on Object {
    return null;
  }
  return null;
}

/// This process's user ID (`getuid`, which cannot fail).
int ownUid() => DynamicLibrary.process().lookupFunction<Uint32 Function(), int Function()>('getuid')();

/// `null` when the window may talk to the process at the other end of [socket]; otherwise why it may not. [peer] and
/// [uid] stand in for the system in tests.
String? checkControlPeer(Socket socket, {SocketPeer? Function(Socket socket)? peer, int Function()? uid}) {
  final p = (peer ?? socketPeer)(socket);
  if (p == null) return 'the system did not say which program answers on the daemon\'s socket';
  final me = (uid ?? ownUid)();
  if (p.uid != me) {
    return 'the program that answers on the daemon\'s socket runs as another user (uid ${p.uid}${p.pid == null ? '' : ', '
        'process ${p.pid}'})';
  }
  return null;
}
