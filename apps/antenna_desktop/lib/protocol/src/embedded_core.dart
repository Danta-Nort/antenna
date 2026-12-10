// SPDX-License-Identifier: AGPL-3.0-only
// The embedded core (D-152, crates/antenna-mobile): on a phone the daemon's node runs inside the app's process and the
// app reaches it over in-process connections instead of a unix socket (dart:io has no unix sockets on iOS, and nothing
// outside the app should reach the core). The lines on a connection are the control protocol's, so [XControlClient]
// and everything above it are the window's own code.
//
// The C ABI (crates/antenna-mobile/src/ffi.rs) sends the core's bytes through one callback from a core thread. A
// `NativeCallable.listener` only queues each call for this isolate, so the bytes stay the core's allocation until they
// are copied here and handed back to `antenna_mobile_free`. Pure Dart (dart:ffi), no Flutter: the same code runs in
// the tests on Linux against the core built as a shared library.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _OnDataC = Void Function(Int64 conn, Pointer<Uint8> bytes, Int64 len);
typedef _StartC = Int32 Function(Pointer<Utf8> dataDir, Pointer<Utf8> linksDir, Pointer<Utf8> relay,
    Pointer<Utf8> bindIp, Pointer<NativeFunction<_OnDataC>> onData);
typedef _StartD = int Function(Pointer<Utf8> dataDir, Pointer<Utf8> linksDir, Pointer<Utf8> relay,
    Pointer<Utf8> bindIp, Pointer<NativeFunction<_OnDataC>> onData);

/// Why the embedded core did not start or a connection failed (the C ABI's `ERR_*` and the core's own words).
final class EmbeddedCoreException implements Exception {
  const EmbeddedCoreException(this.code, this.message);

  /// The C ABI's negative code: -1 argument, -2 already running, -3 did not start, -4 not running, -5 closed.
  final int code;
  final String message;

  @override
  String toString() => 'EmbeddedCoreException($code: $message)';
}

/// One in-process control connection: the core's bytes come on [input]; [add] writes, [close] ends the app's side.
final class EmbeddedConnection {
  EmbeddedConnection._(this._core, this.id);

  final EmbeddedCore _core;

  /// The core's connection ID.
  final int id;
  final _input = StreamController<List<int>>();
  bool _closed = false;

  /// The core's bytes, in order; done when the core ended the connection.
  Stream<List<int>> get input => _input.stream;

  /// Writes bytes to the core. Throws [EmbeddedCoreException] when the connection or the core is gone.
  void add(List<int> bytes) {
    if (_closed) throw const EmbeddedCoreException(-5, 'the connection is closed');
    _core._write(id, bytes);
  }

  /// Ends the app's side: the core sees the end of the stream (during pairing, a refusal).
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _core._close(id);
  }
}

/// The core in this process. One per process: [EmbeddedCore.open] binds the library, [start] starts the node.
final class EmbeddedCore {
  EmbeddedCore._(DynamicLibrary lib)
      : _lib = lib,
        _start = lib.lookupFunction<_StartC, _StartD>('antenna_mobile_start'),
        _open = lib.lookupFunction<Int64 Function(), int Function()>('antenna_mobile_open'),
        _writeC = lib.lookupFunction<Int32 Function(Int64, Pointer<Uint8>, Int64), int Function(int, Pointer<Uint8>, int)>(
            'antenna_mobile_write'),
        _closeC = lib.lookupFunction<Void Function(Int64), void Function(int)>('antenna_mobile_close'),
        _free = lib.lookupFunction<Void Function(Pointer<Uint8>, Int64), void Function(Pointer<Uint8>, int)>(
            'antenna_mobile_free'),
        _stop = lib.lookupFunction<Int32 Function(), int Function()>('antenna_mobile_stop'),
        _lastError = lib.lookupFunction<Int64 Function(Pointer<Uint8>, Int64), int Function(Pointer<Uint8>, int)>(
            'antenna_mobile_last_error');

  static EmbeddedCore? _instance;

  /// The core of this process, bound to [lib] the first time: on iOS `DynamicLibrary.process()` (the core is linked
  /// into the app), in tests the shared library built from crates/antenna-mobile.
  static EmbeddedCore bind(DynamicLibrary lib) => _instance ??= EmbeddedCore._(lib);

  final DynamicLibrary _lib;
  final _StartD _start;
  final int Function() _open;
  final int Function(int, Pointer<Uint8>, int) _writeC;
  final void Function(int) _closeC;
  final void Function(Pointer<Uint8>, int) _free;
  final int Function() _stop;
  final int Function(Pointer<Uint8>, int) _lastError;

  NativeCallable<_OnDataC>? _callback;
  final _conns = <int, EmbeddedConnection>{};

  /// The node runs.
  bool get running => _callback != null;

  /// Starts the node: [dataDir] (made 0700, locked for the core's life), [linksDir], [relay] (`n0`, `disabled` or a
  /// URL), [bindIp] (direct sockets on this address only; all interfaces by default). The node starts locked; the app
  /// unlocks it with the owner's password over a connection, as the window does.
  void start({required String dataDir, required String linksDir, String relay = 'n0', String? bindIp}) {
    if (running) return;
    final cb = NativeCallable<_OnDataC>.listener(_onData);
    final d = dataDir.toNativeUtf8(), l = linksDir.toNativeUtf8(), r = relay.toNativeUtf8();
    final b = bindIp == null ? nullptr : bindIp.toNativeUtf8();
    final int rc;
    try {
      rc = _start(d, l, r, b, cb.nativeFunction);
    } finally {
      malloc
        ..free(d)
        ..free(l)
        ..free(r);
      if (b != nullptr) malloc.free(b);
    }
    // -2: a core already runs in this process (a hot restart of the Dart side): its callback is gone with the old
    // isolate, so it cannot serve this one.
    if (rc != 0) {
      cb.close();
      throw EmbeddedCoreException(rc, rc == -3 ? _error() : 'the core did not start ($rc)');
    }
    _callback = cb;
  }

  /// The phone's device key (D-164: 32 bytes the platform keeps for this phone) for the node started next, so the core
  /// keeps a device slot while it is unlocked and a background read can open it while the app is away (D-168). `false`
  /// when the key was refused (not 32 bytes) or the core has no device slots.
  bool setDeviceKey(Uint8List key) {
    final int Function(Pointer<Uint8>, int) f;
    try {
      f = _lib.lookupFunction<Int32 Function(Pointer<Uint8>, Int64), int Function(Pointer<Uint8>, int)>(
          'antenna_mobile_device_key');
    } on ArgumentError {
      return false;
    }
    final p = malloc<Uint8>(key.isEmpty ? 1 : key.length);
    try {
      p.asTypedList(key.isEmpty ? 1 : key.length).setRange(0, key.length, key);
      return f(p, key.length) == 0;
    } finally {
      p.asTypedList(key.isEmpty ? 1 : key.length).fillRange(0, key.isEmpty ? 1 : key.length, 0);
      malloc.free(p);
    }
  }

  /// The SFrame key of one group-call participant's KID in the group's current epoch (D-202, D-210): leaf [index],
  /// KID context [ctx]. It comes from the core in this process, never over a control connection (D-203); the caller
  /// hands it to the frame cryptor and wipes its copy. `null` when the core refuses it: the group moved past [epoch]
  /// (read the call again), the leaf is nobody's, or the node is out or locked.
  Uint8List? groupCallKey(String group, {required int epoch, required int index, required int ctx}) {
    final int Function(Pointer<Utf8>, int, int, int, Pointer<Uint8>, int) f;
    try {
      f = _lib.lookupFunction<Int64 Function(Pointer<Utf8>, Uint64, Uint32, Uint64, Pointer<Uint8>, Int64),
          int Function(Pointer<Utf8>, int, int, int, Pointer<Uint8>, int)>('antenna_mobile_group_call_key');
    } on ArgumentError {
      return null;
    }
    const cap = 64;
    final g = group.toNativeUtf8();
    final out = malloc<Uint8>(cap);
    try {
      final n = f(g, epoch, index, ctx, out, cap);
      if (n <= 0 || n > cap) return null;
      return Uint8List.fromList(out.asTypedList(n));
    } finally {
      out.asTypedList(cap).fillRange(0, cap, 0);
      malloc.free(out);
      malloc.free(g);
    }
  }

  /// Opens a control connection.
  EmbeddedConnection open() {
    final id = _open();
    if (id <= 0) throw EmbeddedCoreException(id, 'the core is not running');
    return _conns[id] = EmbeddedConnection._(this, id);
  }

  /// Stops the node (it locks: endpoints closed, keys wiped from memory). Open connections end.
  void stop() {
    if (!running) return;
    _stop();
    for (final c in _conns.values.toList()) {
      c._closed = true;
      unawaited(c._input.close());
    }
    _conns.clear();
    _callback?.close();
    _callback = null;
  }

  void _write(int id, List<int> bytes) {
    final n = bytes.length;
    final p = malloc<Uint8>(n == 0 ? 1 : n);
    try {
      p.asTypedList(n == 0 ? 1 : n).setRange(0, n, bytes);
      final rc = _writeC(id, p, n);
      if (rc != 0) throw EmbeddedCoreException(rc, 'the connection is closed');
    } finally {
      malloc.free(p);
    }
  }

  void _close(int id) => _closeC(id);

  void _onData(int id, Pointer<Uint8> bytes, int len) {
    final Uint8List? copy;
    if (len > 0) {
      copy = Uint8List.fromList(bytes.asTypedList(len));
      _free(bytes, len);
    } else {
      copy = null;
    }
    final c = _conns[id];
    if (c == null) return;
    if (copy != null) {
      c._input.add(copy);
    } else {
      _conns.remove(id);
      c._closed = true;
      unawaited(c._input.close());
    }
  }

  String _error() {
    final p = malloc<Uint8>(1024);
    try {
      final n = _lastError(p, 1024);
      return utf8.decode(p.asTypedList(n.clamp(0, 1024)), allowMalformed: true);
    } finally {
      malloc.free(p);
    }
  }
}
