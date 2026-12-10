// SPDX-License-Identifier: AGPL-3.0-only
// The phone app in the background (D-164, MAILBOX §6.5). The core's data folder is shared with the Notification Service
// Extension, which reads the mailboxes and decrypts while the app sleeps; one process writes at a time. So when the app
// goes to the background the core parks its node (the session and the database close, the owner's sessions stay) and
// gives the folder up, and when the app comes back it takes the folder back (waiting for an extension still at work),
// opens the node again with the device slot and processes what the extension left in the spool, before the app reads
// any mailbox. Meanwhile the core answers `locked`: that is the park, not the owner's lock, and the screens stay as
// they were. If the node could not open again by itself (no device slot: the owner locked Antenna, or the keychain
// was unavailable), the app shows the lock screen and the owner unlocks with Face ID or the password.
// Server first (D-181): a send the owner just made is waited for (at most [sendWait]) before the park, and the core's
// park first puts the copies of what was sent into the contacts' mailboxes, all under iOS's background task, so a
// message written a second before the swipe-away still arrives.
// Every request made while the core is parked or opening again (the app just came back to the front), or locked for
// the owner's PIN or Face ID, waits for the core in the daemon client's one gate (`CoreGate`, with this mixin as its
// [CoreDoor]) and then goes: the person never sees the park's `locked`, whatever the action. A message stays in the
// chat as sending meanwhile. The wait has a bound ([coreOpenWait]): a core that stays closed fails the request with
// `locked`.
// A call's VoIP push (D-209) opens the node in the background ([holdForCallPush]) and keeps it open for a while, so the
// offer read from the mailbox reaches the app while CallKit rings, and the call then holds it ([parkHeld]). The hold
// ends as soon as no call is left ([endCallPushHold]: CallKit's last call gone, the app's call over), never only by a
// timer: iOS suspends the app without running Dart's timers, and a node left open then ends the app (T-32,
// `0xdead10cc`). The iPhone's guard (a background task over every open of the core in the background) releases the
// core at its expiry whatever the Dart side does; a call that then needs the node opens it again ([coreForCall]).
// A push that launched a closed app (iOS ended it, or it was swiped away) finds the node locked, not parked: no owner
// session survives a process. The app then holds a session for calls only ([openCallSession], D-217): the core opens
// the node from the device slot for it, the call connects from the lock screen, the app's own gate stays up, and the
// node locks again when the call is over ([closeCallSession]).
// Computers have no [ParkHost]: nothing here runs there.

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../host/phone_platform.dart';
import '../protocol/x_control.dart';

mixin ParkMixin on ChangeNotifier implements CoreDoor {
  /// iOS's side; `null` on a computer.
  ParkHost? parkHost;

  /// The core is parked (or on its way there, or back): its `locked` answers are not the owner's lock.
  bool parked = false;

  AppLifecycleListener? _parkLife;
  Future<void>? _parking;

  /// Sends in progress (D-181): the park waits for them first.
  final Set<Future<void>> _sending = {};

  /// The longest a park waits for sends in progress; the core then puts their copies within its own limit, and both
  /// fit in the time iOS gives a background task.
  static const sendWait = Duration(seconds: 8);

  /// [f] is a send the owner made: a park that starts before it ends waits for it, at most [sendWait].
  Future<T> parkWaitsFor<T>(Future<T> f) {
    if (parkHost == null) return f;
    final done = f.then<void>((_) {}, onError: (Object _) {});
    _sending.add(done);
    unawaited(done.whenComplete(() => _sending.remove(done)));
    return f;
  }

  /// The core takes the owner's sends: its node is unlocked and the window's session open (not the lock screen).
  bool get coreTakesSends;

  /// The longest a request waits for the core to open (the gate's bound): longer than the core's longest way back
  /// (it waits up to 35 s for the extension) and a Face ID or PIN at the lock screen. A request still waiting then
  /// fails with `locked`, as any request to a closed core does, and the action says so where it shows.
  @visibleForTesting
  Duration coreOpenWait = const Duration(minutes: 2);

  @override
  bool get coreCloses => parkHost != null;

  /// The core takes a call's own steps: the owner is in, or a calls-only session is open (D-217).
  bool get coreTakesCalls => coreTakesSends;

  /// A parked core takes nothing; a call's own steps need the owner or a calls-only session, anything else the owner.
  @override
  bool coreOpenFor(CoreNeed need) => switch (need) {
        CoreNeed.nothing => true,
        CoreNeed.node => !parked && coreTakesCalls,
        CoreNeed.owner => !parked && coreTakesSends,
      };

  /// A call's step waits as long as a call waits for the node ([callCoreWait]): a ringing call cannot wait minutes.
  @override
  Future<bool> coreOpens(CoreNeed need) =>
      _until(() => coreOpenFor(need), within: need == CoreNeed.owner ? coreOpenWait : callCoreWait);

  /// [f] runs once the core takes the owner's requests: at once when it does, after the gate's wait otherwise, never
  /// when the wait ran out.
  void onceCoreOpen(void Function() f) {
    if (!coreCloses || coreOpenFor(CoreNeed.owner)) {
      f();
    } else {
      unawaited(coreOpens(CoreNeed.owner).then((open) {
        if (open) f();
      }));
    }
  }

  final List<_Waiter> _openWaiters = [];
  bool _parkDisposed = false;

  /// Waits until [ok] holds, checked at every change of the model and of the park: `true` then, `false` when [within]
  /// ran out first or the model went away.
  Future<bool> _until(bool Function() ok, {required Duration within}) {
    if (ok()) return Future.value(true);
    if (_parkDisposed) return Future.value(false);
    final w = _Waiter(ok);
    w.timer = Timer(within, () => w.end(false));
    _openWaiters.add(w);
    addListener(w.check);
    return w.done.future.whenComplete(() {
      w.timer?.cancel();
      _openWaiters.remove(w);
      if (!_parkDisposed) removeListener(w.check);
    });
  }

  void _parkChanged() {
    for (final w in List.of(_openWaiters)) {
      w.check();
    }
  }

  /// Park when the app goes to the background, resume when it comes back.
  void attachPark(ParkHost host) {
    parkHost = host;
    _parkLife ??= AppLifecycleListener(
      onPause: () {
        wentToBackground();
        unawaited(parkNow());
      },
      onResume: () => unawaited(resumeNow()),
    );
  }

  /// The app went to the background for real (`paused`, never the `inactive` of a Face ID sheet or a system picker).
  void wentToBackground() {}

  /// The model stops listening to the core (its subscription would end with `locked`).
  void beforePark();

  /// The core is back: [unlocked] when its node opened again, otherwise the owner unlocks it.
  Future<void> afterResume({required bool unlocked});

  /// Whether the core's node is unlocked now (`status`).
  Future<bool> coreUnlocked();

  /// A call needs the node while the app is not unlocked (a launch in the background for a call, D-217): a session
  /// for calls only, and the call's events. Nothing on a computer.
  Future<void> openCallSession() async {}

  /// No call is left: the calls-only session ends, and the core locks a node it opened for it (D-217).
  Future<void> closeCallSession() async {}

  /// Something must keep the node open in the background: a call (its signalling and hang-up come through the
  /// node's long poll of its mailboxes, D-201).
  bool get parkHeld => false;

  /// How long a call's VoIP push keeps the node open in the background (D-209): a ring lasts a minute.
  static const callPushHold = Duration(seconds: 70);

  /// Until when a call's VoIP push holds the node open.
  DateTime? _callPushUntil;
  Timer? _callPushTimer;

  bool get _held => parkHeld || (_callPushUntil?.isAfter(DateTime.now()) ?? false);

  /// A call's VoIP push rang CallKit (D-209): the node opens now, in the background, and stays open for
  /// [callPushHold], so the call's offer arrives and an answer from the lock screen connects.
  Future<void> holdForCallPush() async {
    if (parkHost == null) return;
    _callPushUntil = DateTime.now().add(callPushHold);
    _callPushTimer?.cancel();
    _callPushTimer = Timer(callPushHold, () {
      _callPushUntil = null;
      _callPushTimer = null;
      parkHoldEnded();
    });
    await resumeNow();
    await openCallSession();
  }

  /// The app went to the background while [parkHeld]: it parks once the hold ends ([parkHoldEnded]).
  bool _parkDeferred = false;

  /// No call is left (CallKit's last call gone, or the app's call over): a VoIP push's hold ends now, not when its
  /// timer would have fired (T-32), and a node open in the background parks.
  void endCallPushHold() {
    _callPushUntil = null;
    _callPushTimer?.cancel();
    _callPushTimer = null;
    unawaited(closeCallSession());
    parkHoldEnded();
  }

  /// A call needs the node now (an answer, maybe from the lock screen): a core the iPhone released at a background
  /// task's expiry, or a node parked meanwhile, opens again, and an open on its way is waited for, at most
  /// [callCoreWait] (T-32).
  Future<void> coreForCall() async {
    if (parkHost == null) return;
    await resumeNow();
    await _until(() => !parked && !_resuming, within: callCoreWait);
    await openCallSession();
  }

  /// The longest a call waits for the node to open again: the core waits up to 35 s for the extension.
  static const callCoreWait = Duration(seconds: 40);

  /// The hold ended: park now if the app is still in the background.
  void parkHoldEnded() {
    if (!_parkDeferred) return;
    _parkDeferred = false;
    final s = WidgetsBinding.instance.lifecycleState;
    if (s == AppLifecycleState.paused || s == AppLifecycleState.hidden) unawaited(parkNow());
  }

  /// A resume is on its way ([resumeNow]): a pause meanwhile parks again once it is done.
  bool _resuming = false;
  bool _parkAfterResume = false;

  bool get _inBackground {
    final s = WidgetsBinding.instance.lifecycleState;
    return s == AppLifecycleState.paused || s == AppLifecycleState.hidden;
  }

  /// The app went to the background.
  Future<void> parkNow() async {
    final host = parkHost;
    if (host == null) return;
    // The app went away again while the core was still opening (it may wait up to 35 s for the extension): the core
    // would open in the background holding the data folder, and iOS ends an app suspended so (T-14). Park after it
    if (_resuming) {
      _parkAfterResume = true;
      return;
    }
    if (parked) return;
    if (_held) {
      _parkDeferred = true;
      return;
    }
    if (_sending.isNotEmpty) {
      await Future.wait(_sending.toList()).timeout(sendWait, onTimeout: () => <void>[]);
      // Back in the front meanwhile, or parked by another call: nothing to do
      final s = WidgetsBinding.instance.lifecycleState;
      if (parked || s == AppLifecycleState.resumed || s == AppLifecycleState.inactive) return;
    }
    parked = true;
    _parkChanged();
    beforePark();
    final done = Completer<void>();
    _parking = done.future;
    try {
      await host.park();
    } on Exception catch (e) {
      debugPrint('park: $e');
    } finally {
      done.complete();
    }
  }

  /// The app is in the front again, or a call's VoIP push opens the node while it stays in the background
  /// ([holdForCallPush]: the hold keeps it from parking again at once).
  Future<void> resumeNow() async {
    _parkDeferred = false;
    final host = parkHost;
    if (host == null || _resuming) return;
    // The iPhone released the core by itself at a background task's expiry (T-14): it is parked, or locked
    if (!parked && host is ParkReleases && await (host as ParkReleases).takeReleased()) {
      parked = true;
      beforePark();
    }
    if (!parked) return;
    _resuming = true;
    try {
      await _parking;
      var rc = -1;
      try {
        rc = await host.resume();
      } on Exception catch (e) {
        debugPrint('resume: $e');
      }
      final unlocked = rc == 0 && await coreUnlocked();
      parked = false;
      // Requests that waited for the core go now, not after the screens' own reads below
      if (unlocked) _parkChanged();
      await afterResume(unlocked: unlocked);
    } finally {
      _resuming = false;
    }
    // Sends that waited for the core go now (or, when it came back locked, after the owner's unlock)
    _parkChanged();
    if (_parkAfterResume || _inBackground) {
      _parkAfterResume = false;
      if (_inBackground) await parkNow();
    }
  }

  void disposePark() {
    _parkLife?.dispose();
    _parkLife = null;
    _callPushTimer?.cancel();
    _callPushTimer = null;
    // The model goes away: what still waits for the core fails now instead of at the bound
    for (final w in List.of(_openWaiters)) {
      removeListener(w.check);
      w.end(false);
    }
    _parkDisposed = true;
  }
}

/// One wait for the core ([ParkMixin._until]).
final class _Waiter {
  _Waiter(this.ok);
  final bool Function() ok;
  final done = Completer<bool>();
  Timer? timer;

  void check() {
    if (ok()) end(true);
  }

  void end(bool open) {
    if (!done.isCompleted) done.complete(open);
  }
}
