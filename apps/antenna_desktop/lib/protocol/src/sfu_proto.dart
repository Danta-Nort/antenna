// SPDX-License-Identifier: AGPL-3.0-only
// The SFU's signalling messages (LiveKit's `livekit_rtc.proto` and `livekit_models.proto`, protocol 16; D-210): the
// few fields a group call uses, encoded and decoded by hand in the protobuf wire format (varints and length-delimited
// fields). Unknown fields are skipped, as protobuf requires; nothing here is cryptographic. Field numbers are LiveKit's
// (github.com/livekit/protocol v1.55.0): `test/protocol/sfu_signal_test.dart` checks the bytes, and
// `live_group_call_test.dart` the whole exchange against a real LiveKit server. Pure Dart.

import 'dart:convert';
import 'dart:typed_data';

import 'errors.dart';

/// A protobuf message being written.
final class PbWriter {
  final BytesBuilder _b = BytesBuilder(copy: false);

  void _varint(int v) {
    // Negative values (int64) take ten bytes, as protobuf writes them
    var x = BigInt.from(v).toUnsigned(64);
    final m = BigInt.from(0x7f);
    while (x > m) {
      _b.addByte((x & m).toInt() | 0x80);
      x = x >> 7;
    }
    _b.addByte(x.toInt());
  }

  void _key(int field, int wire) => _varint((field << 3) | wire);

  /// A varint field (int32, int64, uint32, bool, enum); proto3 leaves out zero.
  void int64(int field, int v) {
    if (v == 0) return;
    _key(field, 0);
    _varint(v);
  }

  void boolean(int field, bool v) => int64(field, v ? 1 : 0);

  void bytes(int field, List<int> v) {
    _key(field, 2);
    _varint(v.length);
    _b.add(v);
  }

  /// A string field; proto3 leaves out the empty string.
  void string(int field, String v) {
    if (v.isEmpty) return;
    bytes(field, utf8.encode(v));
  }

  void message(int field, PbWriter m) => bytes(field, m.toBytes());

  Uint8List toBytes() => _b.toBytes();
}

/// A protobuf message being read: every field by number, repeated ones in order.
final class PbMessage {
  PbMessage._(this._fields);

  /// Parses [b]; a malformed message is an [XProtocolException].
  factory PbMessage.parse(List<int> b) {
    final fields = <int, List<Object>>{};
    var i = 0;
    int varint() {
      var shift = 0;
      var v = BigInt.zero;
      while (true) {
        if (i >= b.length || shift > 63) throw const XProtocolException('sfu: truncated varint');
        final c = b[i++];
        v |= BigInt.from(c & 0x7f) << shift;
        if (c & 0x80 == 0) return v.toSigned(64).toInt();
        shift += 7;
      }
    }

    while (i < b.length) {
      final key = varint();
      final field = key >> 3;
      final Object value;
      switch (key & 7) {
        case 0:
          value = varint();
        case 1:
          if (i + 8 > b.length) throw const XProtocolException('sfu: truncated fixed64');
          value = Uint8List.fromList(b.sublist(i, i + 8));
          i += 8;
        case 2:
          final n = varint();
          if (n < 0 || i + n > b.length) throw const XProtocolException('sfu: truncated field');
          value = Uint8List.fromList(b.sublist(i, i + n));
          i += n;
        case 5:
          if (i + 4 > b.length) throw const XProtocolException('sfu: truncated fixed32');
          value = Uint8List.fromList(b.sublist(i, i + 4));
          i += 4;
        default:
          throw XProtocolException('sfu: wire type ${key & 7}');
      }
      (fields[field] ??= []).add(value);
    }
    return PbMessage._(fields);
  }

  final Map<int, List<Object>> _fields;

  bool has(int field) => _fields.containsKey(field);

  int int64(int field) {
    final v = _fields[field]?.last;
    return v is int ? v : 0;
  }

  bool boolean(int field) => int64(field) != 0;

  Uint8List? bytes(int field) {
    final v = _fields[field]?.last;
    return v is Uint8List ? v : null;
  }

  String string(int field) {
    final v = bytes(field);
    return v == null ? '' : utf8.decode(v, allowMalformed: true);
  }

  PbMessage? message(int field) {
    final v = bytes(field);
    return v == null ? null : PbMessage.parse(v);
  }

  List<PbMessage> messages(int field) =>
      [for (final v in _fields[field] ?? const <Object>[]) if (v is Uint8List) PbMessage.parse(v)];
}
