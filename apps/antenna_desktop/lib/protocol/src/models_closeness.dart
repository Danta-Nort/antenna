// SPDX-License-Identifier: AGPL-3.0-only
// Closeness and the wake signal (x-control/9, CONTROL §42, PROTOCOL §30, D-174; experimental): the levels a contact
// can be kept at, the `ring_state` reply, the `ring` event and the wake rows of the history. A part of models.dart.
// The receiving node enforces every rule (who may ring, the limits, what a level hides); these models only carry what
// it says.

part of 'models.dart';

/// How close the owner keeps a contact (CONTROL §42, docs/proposals/CIRCLES.md §2). Absent on a message request, a
/// pending contact and from a daemon without closeness.
abstract final class Closeness {
  /// Can't reach the owner: messages and calls are dropped silently, the contact is not told.
  static const blocked = 'blocked';

  /// Messages only, without sound or banner; calls arrive as missed.
  static const limited = 'limited';

  /// The default, as any messenger.
  static const normal = 'normal';

  /// Sees presence at any trust level; a call that rings may break Focus (iOS: time-sensitive). Messages notify as
  /// normal (D-174, amended 2026-12-09).
  static const close = 'close';

  /// As close, and may wake the owner with the wake signal.
  static const family = 'family';

  /// From the farthest to the closest, the order the picker shows.
  static const all = [blocked, limited, normal, close, family];
}

/// The kinds of a wake row and of `ring_send` (PROTOCOL §30).
abstract final class RingKind {
  /// "Anna is calling you".
  static const wake = 'wake';

  /// "Anna needs help".
  static const sos = 'sos';

  /// The answer "I'm OK" to a wake (history rows only).
  static const ok = 'ok';
}

/// How the owner answered a wake that rang here (`ring_answer`).
abstract final class RingAnswer {
  /// Sends "I'm OK" back.
  static const ok = 'ok';

  /// The contact's next wake within 10 minutes will not ring here.
  static const dismiss = 'dismiss';

  /// Recorded; the app starts the call.
  static const answer = 'answer';
}

/// The wake part of a history row (`kind: "wake"`, empty text).
final class WakeInfo {
  const WakeInfo({required this.kind, this.ref, this.rang, this.answer});

  factory WakeInfo.fromJson(Json j) => WakeInfo(
        kind: _optStr(j, 'kind') ?? RingKind.wake,
        ref: _optStr(j, 'ref'),
        rang: j['rang'] is bool ? j['rang']! as bool : null,
        answer: _optStr(j, 'answer'),
      );

  /// [RingKind]: `wake`, `sos` or `ok`.
  final String kind;

  /// With `ok`: the message ID of the wake it answers (64 hex).
  final String? ref;

  /// The receiver's rows: the wake rang here (`false`: it arrived as an ordinary item).
  final bool? rang;

  /// The receiver's rows, once answered: [RingAnswer].
  final String? answer;

  bool get isOk => kind == RingKind.ok;
  bool get isSos => kind == RingKind.sos;

  @override
  String toString() => 'WakeInfo($kind)';
}

/// A wake that rang here and waits for the owner: the `ring` event, and an item of `ring_state.ringing`.
final class RingInfo {
  const RingInfo({
    required this.id,
    required this.contact,
    required this.linkId,
    required this.kind,
    required this.ts,
    this.receivedMs,
  });

  factory RingInfo.fromJson(Json j, {String contact = '', String linkId = ''}) => RingInfo(
        id: _str(j, 'id'),
        contact: _optStr(j, 'contact') ?? contact,
        linkId: _optStr(j, 'link_id') ?? linkId,
        kind: _optStr(j, 'kind') ?? RingKind.wake,
        ts: _optInt(j, 'ts') ?? 0,
        receivedMs: _optInt(j, 'received_ms'),
      );

  /// The wake's message ID (what `ring_answer` takes).
  final String id;
  final String contact;
  final String linkId;

  /// [RingKind.wake] or [RingKind.sos].
  final String kind;

  /// The sender's time, Unix ms.
  final int ts;

  /// When it arrived here, Unix ms (absent from the event of an older build).
  final int? receivedMs;

  bool get isSos => kind == RingKind.sos;

  @override
  String toString() => 'RingInfo($kind)';
}

/// `ring_state`: where the wake signal stands with one contact.
final class RingStateReply extends Reply {
  const RingStateReply({
    required this.contact,
    required this.linkId,
    this.closeness,
    this.mayRing = false,
    this.nextWakeMs = 0,
    this.nextSosMs = 0,
    this.ringing = const [],
  });

  factory RingStateReply.fromJson(Json j) {
    final contact = _optStr(j, 'contact') ?? '';
    final linkId = _optStr(j, 'link_id') ?? '';
    return RingStateReply(
      contact: contact,
      linkId: linkId,
      closeness: _optStr(j, 'closeness'),
      mayRing: _bool(j, 'may_ring'),
      nextWakeMs: _optInt(j, 'next_wake_ms') ?? 0,
      nextSosMs: _optInt(j, 'next_sos_ms') ?? 0,
      ringing: [for (final r in _list(j, 'ringing')) RingInfo.fromJson(r, contact: contact, linkId: linkId)],
    );
  }

  final String contact;
  final String linkId;

  /// How close this side keeps the contact ([Closeness]).
  final String? closeness;

  /// The contact lets this side wake it.
  final bool mayRing;

  /// When this side may send the next wake or SOS, Unix ms (0: now).
  final int nextWakeMs;
  final int nextSosMs;

  /// The contact's wakes that rang here, are not answered and are at most 5 minutes old.
  final List<RingInfo> ringing;

  /// When this side may send the next one of [kind], Unix ms (0: now).
  int nextOf(String kind) => kind == RingKind.sos ? nextSosMs : nextWakeMs;
}

/// `ring`: a contact's wake or SOS rang here (owner subscriptions). A wake that does not ring is only a `message`.
final class RingEvent extends XEvent {
  const RingEvent(this.ring);
  final RingInfo ring;
}
