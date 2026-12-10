// SPDX-License-Identifier: AGPL-3.0-only
// How close each contact is to the owner, and the "Wake / SOS" signal between family (x-control/9, CONTROL §42,
// PROTOCOL §30, docs/proposals/CIRCLES.md, D-174; experimental). The receiving node decides and enforces everything:
// what a level hides, whether a wake rings, the limits. This state asks, shows what the daemon answered, and keeps
// the wakes that rang here until the owner answers them, with their sound ([RingAlerts]). No text lives here: the
// words of the system's alerts come from the screen through [ringText].
//
// Nothing here is offered to a daemon without closeness: a contact without `closeness` shows no picker and no wake.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../host/ring_alerts.dart';
import '../protocol/x_control.dart';

/// The words of a ring's system alerts, in the app's language: who and why, what to do, the stop button.
typedef RingText = ({String title, String body, String stop}) Function(RingInfo ring);

/// How long a wake that rang stays on screen unanswered (CONTROL §42: `ring_state.ringing` keeps it 5 minutes).
const ringLifetime = Duration(minutes: 5);

mixin ClosenessMixin on ChangeNotifier {
  XDaemon get daemon;

  /// Notify the window (no error after dispose).
  void safeNotify();

  /// Read `contacts` again.
  Future<void> refreshContacts();

  List<ContactInfo> get contacts;
  set contacts(List<ContactInfo> value);

  /// Calls [linkId] (calls.dart).
  Future<void> startCall(String linkId, {required bool video});

  DateTime now();

  /// The ring's sound and the system's alerts; nothing by default (tests, a platform without a way).
  RingAlerts ringAlerts = const NoRingAlerts();

  /// The words of the system's alerts, set by the app's root; without them the alerts carry no text.
  RingText? ringText;

  /// What `ring_state` last said per contact (by link ID): when the next wake may go, whether it may.
  final ringStates = <String, RingStateReply>{};

  /// The wakes that rang here and wait for the owner, oldest first; the first is on screen.
  final List<RingInfo> ringing = [];

  /// A wake rang here now (an event, not a re-read): the window may notify the owner.
  Stream<RingInfo> get newRings => _newRings.stream;
  final _newRings = StreamController<RingInfo>.broadcast();

  /// The contacts whose level is being set (the picker's spinner).
  final closenessBusy = <String>{};

  Timer? _expiry;
  bool _prepared = false;
  final _ringSeenAt = <String, DateTime>{};

  /// The wake on screen.
  RingInfo? get ringOnScreen => ringing.firstOrNull;

  /// The contact's level can be shown and changed: an accepted contact of a daemon that reports levels.
  bool closenessShown(ContactInfo c) => c.closeness != null && c.state == ContactState.active;

  /// The wake button shows: the contact lets this side wake it.
  bool canRing(ContactInfo c) => c.mayRing && c.state == ContactState.active && !c.blocked;

  void _replace(String linkId, ContactInfo Function(ContactInfo c) f) {
    final i = contacts.indexWhere((c) => c.linkId == linkId);
    if (i < 0) return;
    contacts = [...contacts]..[i] = f(contacts[i]);
  }

  /// Keep the contact on [linkId] at [level]: shown at once, the daemon's answer after; a refusal puts the old level
  /// back. Returns the error or `null`.
  Future<Object?> setCloseness(String linkId, String level) async {
    final c = contacts.where((x) => x.linkId == linkId).firstOrNull;
    if (c == null || c.closeness == level) return null;
    final before = c.closeness;
    _replace(linkId, (x) => x.copyWith(closeness: level));
    closenessBusy.add(linkId);
    safeNotify();
    try {
      final updated = await daemon.closenessSet(linkId, level);
      if (updated != null) {
        _replace(linkId, (x) => x.copyWith(closeness: updated.closeness ?? level, mayRing: updated.mayRing));
      } else {
        unawaited(refreshContacts());
      }
      // Family may wake the owner: ask once now for what rings through silent mode, not in the middle of a ring.
      if (level == Closeness.family) unawaited(_prepare());
      // A contact moved away from Family wakes nothing any more: its waiting rings go quietly.
      if (level != Closeness.family) _dropRingsOf(linkId);
      return null;
    } on XClientException catch (e) {
      _replace(linkId, (x) => x.copyWith(closeness: before));
      return e;
    } finally {
      closenessBusy.remove(linkId);
      safeNotify();
    }
  }

  Future<void> _prepare() async {
    if (_prepared) return;
    _prepared = true;
    await ringAlerts.prepare();
  }

  /// `ring_state` of the contact on [linkId]; `null` when the daemon could not answer.
  Future<RingStateReply?> refreshRingState(String linkId) async {
    try {
      final r = await daemon.ringState(linkId);
      ringStates[linkId] = r;
      _takeRinging(linkId, r.ringing);
      safeNotify();
      return r;
    } on XClientException catch (e) {
      debugPrint('ring_state: ${e.runtimeType}');
      return null;
    }
  }

  /// Wake the contact on [linkId] ([RingKind.wake] or [RingKind.sos]). Returns the error or `null`; after a refusal
  /// the state is read again, so the screen can say when the next one may go.
  Future<Object?> sendRing(String linkId, String kind) async {
    try {
      final r = await daemon.ringSend(linkId, kind);
      ringStates[linkId] = r;
      safeNotify();
      return null;
    } on XControlException catch (e) {
      if (e.code == XErrorCode.rateLimited) unawaited(refreshRingState(linkId));
      // The contact no longer lets this side wake it: the button goes with the next `contacts`.
      if (e.code == XErrorCode.forbidden) unawaited(refreshContacts());
      return e;
    } on XClientException catch (e) {
      return e;
    }
  }

  /// A `ring` event: the wake rang here.
  void onRingEvent(RingInfo r) {
    if (ringing.any((x) => x.id == r.id)) return;
    _addRing(r);
    _newRings.add(r);
    safeNotify();
  }

  void _addRing(RingInfo r) {
    ringing.add(r);
    _ringSeenAt[r.id] = now();
    unawaited(_prepare());
    final text = ringText?.call(r);
    unawaited(ringAlerts.start(
        id: r.id, title: text?.title ?? '', body: text?.body ?? '', stop: text?.stop ?? '', sos: r.isSos));
    _scheduleExpiry();
  }

  void _drop(RingInfo r) {
    ringing.removeWhere((x) => x.id == r.id);
    _ringSeenAt.remove(r.id);
    unawaited(ringAlerts.stop(r.id));
  }

  void _dropRingsOf(String linkId) {
    for (final r in [...ringing]) {
      if (r.linkId == linkId) _drop(r);
    }
  }

  /// The daemon's list of [linkId]'s waiting wakes replaces what the app keeps for that contact.
  void _takeRinging(String linkId, List<RingInfo> fresh) {
    final ids = {for (final r in fresh) r.id};
    for (final r in [...ringing]) {
      if (r.linkId == linkId && !ids.contains(r.id)) _drop(r);
    }
    for (final r in fresh) {
      if (!ringing.any((x) => x.id == r.id)) _addRing(r);
    }
  }

  /// A wake rings 5 minutes at most here (from when it arrived): then it is a missed wake in the chat.
  void _scheduleExpiry() {
    _expiry?.cancel();
    if (ringing.isEmpty) return;
    DateTime ends(RingInfo r) {
      final at = r.receivedMs == null
          ? (_ringSeenAt[r.id] ?? now())
          : DateTime.fromMillisecondsSinceEpoch(r.receivedMs!);
      return at.add(ringLifetime);
    }

    final next = ringing.map(ends).reduce((a, b) => a.isBefore(b) ? a : b);
    final wait = next.difference(now());
    _expiry = Timer(wait.isNegative ? Duration.zero : wait, () {
      final t = now();
      for (final r in [...ringing]) {
        if (!ends(r).isAfter(t)) _drop(r);
      }
      _scheduleExpiry();
      safeNotify();
    });
  }

  /// Answer the wake [r] ([RingAnswer]); `answer` starts a voice call too, even when the daemon no longer knows the
  /// wake (the person wants to talk). Returns the error or `null`.
  Future<Object?> answerRing(RingInfo r, String answer) async {
    _drop(r);
    _scheduleExpiry();
    safeNotify();
    Object? error;
    try {
      ringStates[r.linkId] = await daemon.ringAnswer(r.linkId, id: r.id, answer: answer);
    } on XClientException catch (e) {
      error = e;
    }
    if (answer == RingAnswer.answer) await startCall(r.linkId, video: false);
    safeNotify();
    return error;
  }

  /// "Lower their level": the contact becomes Close at once (its next wake rings nothing), then the ring is
  /// dismissed. Returns the error or `null`.
  Future<Object?> lowerRing(RingInfo r) async {
    final err = await setCloseness(r.linkId, Closeness.close);
    final err2 = await answerRing(r, RingAnswer.dismiss);
    return err ?? err2;
  }

  /// After an unlock and when the app comes back (a notification opened it): the wakes still ringing for each Family
  /// contact, so the ring screen shows.
  Future<void> checkRinging() async {
    for (final c in [...contacts]) {
      if (c.closeness == Closeness.family && c.state == ContactState.active) await refreshRingState(c.linkId);
    }
    // Rings of contacts that are no longer Family (changed on another device) go.
    for (final r in [...ringing]) {
      final c = contacts.where((x) => x.linkId == r.linkId).firstOrNull;
      if (c == null || c.closeness != Closeness.family) _drop(r);
    }
    _scheduleExpiry();
    safeNotify();
  }

  /// Locked or signed out: no ring stays on screen or sounds.
  void clearCloseness() {
    for (final r in [...ringing]) {
      _drop(r);
    }
    _expiry?.cancel();
    _expiry = null;
    ringStates.clear();
    closenessBusy.clear();
  }
}
