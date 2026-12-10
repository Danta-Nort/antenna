// SPDX-License-Identifier: AGPL-3.0-only
// The keys a group call's frame cryptor holds and when (D-210, GROUP-CALLS-READY §3), against a fake cryptor and a
// fake core: rotation on every epoch, own index for sending, the previous epoch kept for 2 s at most and never past
// the next one (after a removal not at all), a rejoin's new context keyed, everything dropped at the end.

import 'dart:async';
import 'dart:typed_data';

import 'package:antenna_desktop/state/group_call_keys.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Sink implements FrameKeySink {
  /// (participant, index) -> the key's first byte; random (dropped) keys are recorded as -1.
  final Map<(String, int), int> keys = {};
  int? senderIndex;
  final Set<Uint8List> issued;
  _Sink(this.issued);

  @override
  Future<void> setKey(String participantId, int keyIndex, Uint8List key) async {
    final real = issued.any((k) => identical(k, key));
    keys[(participantId, keyIndex)] = real ? key.first : -1;
  }

  @override
  Future<void> setSenderKeyIndex(int keyIndex) async => senderIndex = keyIndex;

  /// The cryptor would decrypt a frame sealed with the key named [code] under [participantId]'s KID at [keyIndex].
  bool decrypts(String participantId, int keyIndex, int code) => keys[(participantId, keyIndex)] == code;
}

final class _Timers {
  final List<(Duration, void Function(), bool Function())> pending = [];
  Timer make(Duration d, void Function() f) {
    final t = _FakeTimer();
    pending.add((d, f, () => t.isActive));
    return t;
  }

  void fireAll() {
    for (final (_, f, active) in pending.toList()) {
      if (active()) f();
    }
    pending.clear();
  }
}

final class _FakeTimer implements Timer {
  bool _active = true;
  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}

const alice = CallKeyParticipant(sid: 'aaaaaaaaaaaaaaaa', index: 0, ctx: 11, you: true);
const bob = CallKeyParticipant(sid: 'bbbbbbbbbbbbbbbb', index: 1, ctx: 22);
const carol = CallKeyParticipant(sid: 'cccccccccccccccc', index: 2, ctx: 33);

void main() {
  late Set<Uint8List> issued;
  late _Sink sink;
  late _Timers timers;
  late List<(int, int, int)> asked;
  late int? refuseEpoch;

  // A key's first byte names its epoch, leaf and context, so the test reads which key sits where
  Uint8List? source({required int epoch, required int index, required int ctx}) {
    asked.add((epoch, index, ctx));
    if (epoch == refuseEpoch) return null;
    final k = Uint8List(16)..[0] = (epoch * 16 + index + ctx) % 251;
    issued.add(k);
    return k;
  }

  int code(int epoch, CallKeyParticipant p) => (epoch * 16 + p.index + p.ctx) % 251;

  GroupCallKeyring ring() => GroupCallKeyring(source: source, sink: sink, timer: timers.make);

  setUp(() {
    issued = Set.identity();
    sink = _Sink(issued);
    timers = _Timers();
    asked = [];
    refuseEpoch = null;
  });

  test('every participant is keyed at the epoch index and this device sends with it', () async {
    final r = ring();
    expect(await r.apply(5, [alice, bob]), isTrue);
    expect(sink.senderIndex, 5);
    expect(sink.keys[(alice.sid, 5)], code(5, alice));
    expect(sink.keys[(bob.sid, 5)], code(5, bob));
    // The keys handed over are wiped on this side
    expect(issued.every((k) => k.every((b) => b == 0)), isTrue);
    // Carol joins: only her key is asked for
    asked.clear();
    await r.apply(5, [alice, bob, carol]);
    expect(asked, [(5, carol.index, carol.ctx)]);
    // Bob rejoins with a new context: his new key replaces the old one in the same slot
    final bob2 = CallKeyParticipant(sid: bob.sid, index: bob.index, ctx: 99);
    await r.apply(5, [alice, bob2, carol]);
    expect(sink.keys[(bob.sid, 5)], code(5, bob2));
  });

  test('a new epoch rotates at once and keeps the previous one only for the overlap', () async {
    final r = ring();
    await r.apply(5, [alice, bob, carol]);
    // Carol hangs up but stays in the group; a leaf update makes epoch 6
    await r.apply(6, [alice, bob]);
    expect(sink.senderIndex, 6, reason: 'send with the newest epoch at once');
    expect(sink.keys[(bob.sid, 6)], code(6, bob));
    expect(sink.keys[(bob.sid, 5)], code(5, bob), reason: 'still decrypts what was sent just before');
    expect(sink.keys[(carol.sid, 5)], code(5, carol));
    timers.fireAll();
    await pumpEventQueue();
    for (final p in [alice, bob, carol]) {
      expect(sink.keys[(p.sid, 5)], -1, reason: '${p.sid}: epoch 5 is gone after the overlap');
    }
    expect(sink.keys[(bob.sid, 6)], code(6, bob));
    expect(r.held, {(alice.sid, 6), (bob.sid, 6)});
  });

  test('after a removal a frame sealed under the previous epoch is refused at once, as any participant', () async {
    final r = ring();
    await r.apply(5, [alice, bob, carol]);
    // Carol is removed with epoch 6. She still holds epoch 5's keys: anything she seals under them, as herself or as
    // Alice or Bob (group-only authentication), and anything she reads in flight, must find no key from now on.
    await r.apply(6, [alice, bob], removal: true);
    for (final p in [alice, bob, carol]) {
      expect(sink.decrypts(p.sid, keyIndexOf(5), code(5, p)), isFalse, reason: '${p.sid}: an epoch 5 frame is refused');
    }
    expect(sink.decrypts(bob.sid, keyIndexOf(6), code(6, bob)), isTrue, reason: "Bob's new frames play");
    expect(sink.senderIndex, 6);
    expect(timers.pending, isEmpty, reason: 'nothing of epoch 5 waits for a timer');
    expect(r.held, {(alice.sid, 6), (bob.sid, 6)});
  });

  test('two rotations in a row drop the oldest at once, never past the next epoch', () async {
    final r = ring();
    await r.apply(5, [alice, bob]);
    await r.apply(6, [alice, bob]);
    await r.apply(7, [alice, bob]);
    expect(sink.keys[(bob.sid, 5)], -1, reason: 'epoch 5 went with epoch 7, before its timer');
    expect(sink.keys[(bob.sid, 6)], code(6, bob));
    expect(r.held, {(alice.sid, 6), (bob.sid, 6), (alice.sid, 7), (bob.sid, 7)});
  });

  test('an epoch whose low bits come round overwrites its slot', () async {
    final r = ring();
    await r.apply(3, [alice, bob]);
    await r.apply(19, [alice, bob]);
    expect(keyIndexOf(19), 3);
    expect(sink.senderIndex, 3);
    expect(sink.keys[(bob.sid, 3)], code(19, bob));
    timers.fireAll();
    await pumpEventQueue();
    // Dropping epoch 3 does not wipe the slot epoch 19 now holds
    expect(sink.keys[(bob.sid, 3)], code(19, bob));
  });

  test('a key the core refuses is reported, and an older epoch never comes back', () async {
    final r = ring();
    refuseEpoch = 8;
    expect(await r.apply(8, [alice, bob]), isFalse, reason: 'the caller reads the call again');
    refuseEpoch = null;
    await r.apply(9, [alice, bob]);
    asked.clear();
    expect(await r.apply(8, [alice, bob]), isTrue);
    expect(asked, isEmpty);
    expect(sink.senderIndex, 9);
  });

  test('leaving drops every key', () async {
    final r = ring();
    await r.apply(5, [alice, bob]);
    await r.apply(6, [alice, bob, carol]);
    await r.close();
    expect(sink.keys.values.every((v) => v == -1), isTrue, reason: '${sink.keys}');
    expect(r.held, isEmpty);
    expect(await r.apply(7, [alice]), isFalse);
  });
}
