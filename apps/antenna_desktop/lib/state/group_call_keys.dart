// SPDX-License-Identifier: AGPL-3.0-only
// The keys of one group call for the frame cryptor on the phone (D-202, D-203, D-210; experimental).
//
// Every participant's frames are encrypted under its own SFrame KID: its MLS leaf index and the KID context of its
// join, in the group's current epoch (RFC 9605 §5.2). The core derives each key in this process (EmbeddedCore
// .groupCallKey); this class decides which keys the cryptor holds and when, by the rotation rules of
// GROUP-CALLS-READY §3:
//
// 1. Every epoch change rotates: all participants' keys of the new epoch go in, at key index `epoch % 16` (the KID's
//    own epoch bits, E = 4), and this device's senders switch to that index at once (rule 2: newest epoch, own KID).
// 2. The previous epoch stays for decryption only, for [overlap] (2 s) and never past the next epoch (rule 3). After a
//    removal not even that: whoever left still holds the previous epoch's keys and could inject frames as any
//    participant or read frames in flight (group-only authentication, D-202), so they go as soon as the new ones are
//    in. The cryptor does not say which epoch a frame came under, so "until the sender's first new-epoch frame" is
//    not available here; frames sent just before the commit are lost instead (a moment's gap in sound and picture).
// 4. An index that comes round again (epoch + 16) is simply overwritten (rule 4).
// 5. `left` (this device is out of the group) or the end of the call drops every key (rule 5).
//
// A dropped key is overwritten with random bytes: the cryptor has no "remove", and a random key decrypts nothing.
// No text here: lib/state holds no strings for people.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

/// One participant of the call as the daemon lists it (`group_calls`): its SFU identity, leaf index and context.
final class CallKeyParticipant {
  const CallKeyParticipant({required this.sid, required this.index, required this.ctx, this.you = false});

  final String sid;
  final int index;
  final int ctx;
  final bool you;

  @override
  bool operator ==(Object other) =>
      other is CallKeyParticipant && other.sid == sid && other.index == index && other.ctx == ctx && other.you == you;

  @override
  int get hashCode => Object.hash(sid, index, ctx, you);
}

/// Where a participant's key comes from: the core, in process.
typedef FrameKeySource = Uint8List? Function({required int epoch, required int index, required int ctx});

/// The frame cryptor's side: keys per participant and index, and the index this device's senders encrypt with.
abstract interface class FrameKeySink {
  Future<void> setKey(String participantId, int keyIndex, Uint8List key);
  Future<void> setSenderKeyIndex(int keyIndex);
}

/// The key index of an epoch: its low 4 bits, as in the KID (RFC 9605 §5.2, E = 4).
int keyIndexOf(int epoch) => epoch % 16;

final class GroupCallKeyring {
  GroupCallKeyring({
    required this.source,
    required this.sink,
    this.overlap = const Duration(seconds: 2),
    Random? random,
    Timer Function(Duration, void Function())? timer,
  })  : _random = random ?? Random.secure(),
        _timer = timer ?? Timer.new;

  /// Where the keys come from (the core, in process).
  final FrameKeySource source;

  /// The frame cryptor.
  final FrameKeySink sink;
  final Random _random;
  final Timer Function(Duration, void Function()) _timer;

  /// How long the previous epoch's keys stay for decryption after a rotation (GROUP-CALLS-READY §3 rule 3).
  final Duration overlap;

  int? _epoch;
  // (participant, key index) slots holding a key now, by epoch.
  final Map<int, Set<(String, int)>> _slots = {};
  final Map<int, Timer> _drops = {};
  final Map<String, CallKeyParticipant> _keyed = {};
  bool _closed = false;

  /// The epoch whose keys this device sends with; `null` before the first [apply].
  int? get epoch => _epoch;

  /// Every key now held, as (participant, key index): what a test or a check reads.
  Set<(String, int)> get held => {for (final s in _slots.values) ...s};

  /// The call as it is in [epoch]: keys for every participant not keyed yet (a new join, or a rejoin with a new
  /// context), and on a new epoch a full rotation. [removal]: someone left the group with this epoch, so the previous
  /// epoch's keys go at once instead of after [overlap]. `false` when a key could not be had: the caller reads the
  /// call again (the group moved on) and applies once more.
  Future<bool> apply(int epoch, List<CallKeyParticipant> participants, {bool removal = false}) async {
    if (_closed) return false;
    final previous = _epoch;
    if (previous != null && epoch < previous) return true;
    final rotating = previous != epoch;
    final index = keyIndexOf(epoch);
    if (rotating) {
      _keyed.clear();
      // Rule 4: the slot of epoch - 16 is about to be overwritten; nothing older than the previous epoch survives
      for (final e in _slots.keys.toList()) {
        if (e != previous) await _drop(e);
      }
    }
    var complete = true;
    for (final p in participants) {
      if (_keyed[p.sid] == p) continue;
      final key = source(epoch: epoch, index: p.index, ctx: p.ctx);
      if (key == null) {
        complete = false;
        continue;
      }
      await sink.setKey(p.sid, index, key);
      key.fillRange(0, key.length, 0);
      _keyed[p.sid] = p;
      (_slots[epoch] ??= {}).add((p.sid, index));
    }
    if (rotating) {
      _epoch = epoch;
      await sink.setSenderKeyIndex(index);
      if (previous != null) {
        _drops.remove(previous)?.cancel();
        if (removal) {
          await _drop(previous);
        } else {
          _drops[previous] = _timer(overlap, () => unawaited(_drop(previous)));
        }
      }
    }
    return complete;
  }

  /// This device left the group or the call ended: every key goes (rule 5).
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final t in _drops.values) {
      t.cancel();
    }
    _drops.clear();
    for (final e in _slots.keys.toList()) {
      await _drop(e);
    }
    _keyed.clear();
  }

  Future<void> _drop(int epoch) async {
    _drops.remove(epoch)?.cancel();
    final slots = _slots.remove(epoch);
    if (slots == null) return;
    for (final (sid, index) in slots) {
      // Unless the same slot already holds a newer epoch's key (index came round, or a participant kept its slot)
      if (_slots.values.any((s) => s.contains((sid, index)))) continue;
      await sink.setKey(sid, index, _randomKey());
    }
  }

  Uint8List _randomKey() => Uint8List.fromList(List<int>.generate(16, (_) => _random.nextInt(256)));
}
