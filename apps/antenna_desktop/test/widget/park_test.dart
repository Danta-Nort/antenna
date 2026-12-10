// SPDX-License-Identifier: AGPL-3.0-only
// The phone app in the background (D-164) on the fake daemon and a fake iOS: the core parks and its `locked` answers
// meanwhile are not the owner's lock (the screens stay); back in the front the core resumes first (and processes the
// extension's spool as it opens), and only then does the app read the mailboxes; a core that could not open again by
// itself shows the lock screen; a computer parks nothing. What a notification shows is the owner's choice, kept where
// the extension reads it, and its Settings row appears only when the build has the extension. A call's VoIP push
// (D-209) opens the parked core in the background and holds it open; the hold ends as soon as no call is left, never
// only by its timer (T-32), and a call that needs a core the iPhone released opens it again.

import 'dart:async';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/push_host.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/mailbox.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/home/contact_list.dart';
import 'package:antenna_desktop/ui/phone/phone_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final en = l10nFor('en');

/// iOS's side: parking makes the fake core answer `locked` and ends its subscription, as the real core does.
final class _Park implements ParkHost, ParkReleases {
  _Park(this.d);
  final FakeDaemon d;

  /// What `park` answers: 1 parked, 2 locked instead.
  int parks = 1;

  /// The next resume waits for this (the core waiting for the extension), once.
  Completer<void>? resumeGate;

  /// iOS released the core by itself at a background task's expiry (T-14).
  bool released = false;

  @override
  Future<bool> takeReleased() async {
    final r = released;
    released = false;
    return r;
  }

  @override
  Future<int> park() async {
    d.calls.add('park');
    d.state = DaemonState.locked;
    for (final s in d.dialogs.where((x) => x.request is SubscribeRequest)) {
      s.fail(const XControlException(XErrorCode.locked, 'the app is in the background'));
    }
    return parks;
  }

  @override
  Future<int> resume() async {
    d.calls.add('resume');
    final gate = resumeGate;
    resumeGate = null;
    if (gate != null) await gate.future;
    if (parks == 1) d.state = DaemonState.unlocked;
    return 0;
  }
}

final class _Push implements PushHost, NotifyPreviewHost {
  _Push(this.kept);
  NotifyPreview? kept;
  final saved = <NotifyPreview>[];

  @override
  Future<void> register() async {}

  @override
  Stream<PushEvent> get events => const Stream.empty();

  @override
  Future<NotifyPreview?> preview() async => kept;

  @override
  Future<void> setPreview(NotifyPreview p) async {
    saved.add(p);
    kept = p;
  }
}

FakeDaemon _daemon() => FakeDaemon(contacts: demoContacts(), history: demoHistory())
  ..mailboxEnabled = true
  ..mailboxServers = [defaultMailboxServer];

Future<(AppModel, _Park)> _phone(FakeDaemon d, {NotifyPreview? kept = NotifyPreview.content}) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..mailboxOnByDefault = true;
  final park = _Park(d);
  m
    ..attachPush(_Push(kept))
    ..attachPark(park);
  await m.connect();
  // As after the phone's unlock: the mailbox's state is known
  await m.refreshMailbox();
  await pumpEventQueue();
  return (m, park);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('parked, the core\'s "locked" is not a lock; back in front it resumes before the mailboxes are read', () async {
    final d = _daemon();
    final (m, _) = await _phone(d);
    expect(m.phase, Phase.unlocked);
    await m.parkNow();
    expect(m.parked, isTrue);
    // Meanwhile a refresh waits for the core instead of meeting its `locked`: the screens stay
    int asked() => d.calls.where((c) => c == 'contacts').length;
    final before = asked();
    final refreshed = m.refreshContacts();
    await pumpEventQueue();
    expect(asked(), before, reason: 'nothing goes to a parked core');
    expect(m.phase, Phase.unlocked);
    await m.resumeNow();
    await refreshed.timeout(const Duration(seconds: 5));
    expect(asked(), greaterThan(before), reason: 'the refresh went once the core was open');
    expect(m.parked, isFalse);
    expect(m.phase, Phase.unlocked);
    final resumed = d.calls.lastIndexOf('resume');
    final fetched = d.calls.lastIndexOf('mailbox_fetch');
    expect(resumed, greaterThan(d.calls.lastIndexOf('park')));
    expect(fetched, greaterThan(resumed), reason: 'the spool goes in as the core opens, before any network read');
    expect(d.mailboxFetches, 1);
    m.dispose();
  });

  test('a core that could not open again by itself shows the lock screen', () async {
    final d = _daemon();
    final (m, park) = await _phone(d);
    park.parks = 2;
    await m.parkNow();
    await m.resumeNow();
    expect(m.phase, Phase.locked);
    expect(d.mailboxFetches, 0);
    m.dispose();
  });

  test('a second pause or a resume without a pause does nothing more', () async {
    final d = _daemon();
    final (m, _) = await _phone(d);
    await m.resumeNow();
    expect(d.calls, isNot(contains('resume')));
    await m.parkNow();
    await m.parkNow();
    expect(d.calls.where((c) => c == 'park'), hasLength(1));
    await m.resumeNow();
    m.dispose();
  });

  // Server first (D-181): the owner wrote and swiped the app away within a second. Negative control (seen failing
  // once): `parkNow` without the wait parked while the send was still on its way.
  test('a send in progress when the app goes to the background goes first, then the core parks', () async {
    final d = _daemon();
    final (m, _) = await _phone(d);
    final binding = WidgetsBinding.instance;
    // iOS goes through every state in between, and so does the listener
    void life(List<AppLifecycleState> states) {
      for (final s in states) {
        binding.handleAppLifecycleStateChanged(s);
      }
    }

    const away = [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused];
    const back = [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed];
    final send = Completer<bool>();
    unawaited(m.parkWaitsFor(send.future));
    life(away);
    await pumpEventQueue();
    expect(d.calls, isNot(contains('park')), reason: 'the park waits for the send');
    send.complete(true);
    await pumpEventQueue();
    expect(d.calls, contains('park'));
    life(back);
    for (var i = 0; i < 200 && m.parked; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(m.parked, isFalse);

    // Back in the front before the send ended: nothing parks
    d.calls.clear();
    final again = Completer<bool>();
    unawaited(m.parkWaitsFor(again.future));
    life(away);
    await pumpEventQueue();
    life(back);
    again.complete(true);
    await pumpEventQueue();
    expect(d.calls, isNot(contains('park')));
    expect(m.parked, isFalse);
    m.dispose();
  });

  // D-209: a call's VoIP push while the app sleeps opens the node in the background, and it stays open for the ring.
  // Negative control (seen failing once): `parkNow` without the push's hold parked again right after the resume.
  test('a call push opens the parked core in the background and holds it open', () async {
    final d = _daemon();
    final (m, _) = await _phone(d);
    final binding = WidgetsBinding.instance;
    for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      binding.handleAppLifecycleStateChanged(s);
    }
    for (var i = 0; i < 200 && !m.parked; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(m.parked, isTrue);
    d.calls.clear();
    await m.callPushed('0123456789abcdef0123456789abcdef');
    await pumpEventQueue();
    expect(d.calls, contains('resume'));
    expect(m.parked, isFalse, reason: 'still in the background, the node stays open for the call');
    expect(d.calls.where((c) => c == 'park'), isEmpty);
    // A pause meanwhile does not park it either
    await m.parkNow();
    expect(m.parked, isFalse);
    for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      binding.handleAppLifecycleStateChanged(s);
    }
    await pumpEventQueue();
    m.dispose();
  });

  // T-32 (0xdead10cc on a phone): a call's VoIP push opened the node in the background and only a 70 s Dart timer would
  // have parked it; iOS suspended the app first (the call declined, missed or over), the timer never ran, and the app
  // was ended for the file locks it held. Every way a call ends parks the node at once, without the timer. Negative
  // control (seen failing once): `endCallPushHold` calling only `parkHoldEnded` (the push's hold kept) leaves the node
  // open after each of them.
  for (final (how, end) in <(String, void Function(AppModel))>[
    ('CallKit has no call left (declined or missed before the app took it)', (m) => m.callsGone()),
    ("the app's call is over", (m) => m.callOver()),
  ]) {
    test('a call push in the background: $how parks the node at once', () async {
      final d = _daemon();
      final (m, _) = await _phone(d);
      final binding = WidgetsBinding.instance;
      for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        binding.handleAppLifecycleStateChanged(s);
      }
      for (var i = 0; i < 200 && !m.parked; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(m.parked, isTrue);
      await m.callPushed('0123456789abcdef0123456789abcdef');
      await pumpEventQueue();
      expect(m.parked, isFalse, reason: 'the push opened the node for the ring');
      d.calls.clear();
      end(m);
      for (var i = 0; i < 200 && !m.parked; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(m.parked, isTrue, reason: 'no call is left: nothing may keep the node open in the background');
      expect(d.calls, contains('park'));
      for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        binding.handleAppLifecycleStateChanged(s);
      }
      await pumpEventQueue();
      m.dispose();
    });
  }

  // T-32: the iPhone's guard released the core at its expiry while the pushed call still rang; the answer from the lock
  // screen opens it again before the call needs it. Negative control (seen failing once): `coreForCall` returning
  // at once leaves the core released and no resume is asked.
  test('a call that needs a core the iPhone released opens it again first', () async {
    final d = _daemon();
    final (m, park) = await _phone(d);
    park.released = true;
    d.state = DaemonState.locked;
    d.calls.clear();
    await m.callNeedsCore();
    expect(d.calls, contains('resume'));
    expect(m.parked, isFalse);
    expect(m.phase, Phase.unlocked);
    // A core that was never released asks nothing more
    d.calls.clear();
    await m.callNeedsCore();
    expect(d.calls, isNot(contains('resume')));
    m.dispose();
  });

  // T-13 (an error report from a phone): a text sent right after the app came back to the front, before the core
  // opened again, failed with `locked`. Now it waits for the resume and goes once. Negative control (seen failing
  // once): a daemon client without the gate (`CoreGate`) fails the `send` with `locked` and the entry is failed. Every
  // other action: `resume_gate_test.dart`.
  test('a send while the core is parked waits for the resume and goes once, with no error', () async {
    final d = _daemon()..sendsNeedUnlocked = true;
    final (m, _) = await _phone(d);
    final linkId = m.selected!.linkId;
    await m.parkNow();
    final sent = m.send('on my way');
    await pumpEventQueue();
    expect(d.calls.where((c) => c == 'send'), isEmpty, reason: 'nothing goes to a parked core');
    final entry = m.chatOf(linkId).last;
    expect(entry.text, 'on my way');
    expect(entry.delivery, Delivery.sending);
    await m.resumeNow();
    final r = await sent.timeout(const Duration(seconds: 5));
    expect(r, isNotNull);
    expect(d.calls.where((c) => c == 'send'), hasLength(1));
    expect(m.chatOf(linkId).where((e) => e.text == 'on my way'), hasLength(1));
    expect(m.chatOf(linkId).last.delivery, isNot(Delivery.failed));
    expect(m.lastError, isNull);
    expect(m.phase, Phase.unlocked);
    m.dispose();
  });

  test('a send while the core is locked for the owner waits in the chat and goes after the unlock', () async {
    final d = _daemon()..sendsNeedUnlocked = true;
    final (m, park) = await _phone(d);
    final linkId = m.selected!.linkId;
    park.parks = 2;
    await m.parkNow();
    await m.resumeNow();
    expect(m.phase, Phase.locked);
    final sent = m.send('call me when you can');
    await pumpEventQueue();
    expect(d.calls.where((c) => c == 'send'), isEmpty);
    expect(m.chatOf(linkId).last.delivery, Delivery.sending, reason: 'kept, not failed');
    expect(await m.unlock(d.password), isNull);
    final r = await sent.timeout(const Duration(seconds: 5));
    expect(r, isNotNull);
    expect(d.calls.where((c) => c == 'send'), hasLength(1));
    expect(m.chatOf(linkId).where((e) => e.text == 'call me when you can'), hasLength(1));
    m.dispose();
  });

  // T-14 (an iPhone ended with 0xdead10cc): the app went away again while the core was still opening, so the core
  // opened in the background holding the data folder and nothing parked it. Now it parks once the resume is done.
  // Negative control (seen failing once): without `_parkAfterResume` the second park never came.
  test('a pause while the core is still opening parks it again once it is open', () async {
    final d = _daemon();
    final (m, park) = await _phone(d);
    final binding = WidgetsBinding.instance;
    void life(List<AppLifecycleState> states) {
      for (final s in states) {
        binding.handleAppLifecycleStateChanged(s);
      }
    }

    const away = [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused];
    const back = [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed];
    life(away);
    await pumpEventQueue();
    expect(d.calls.where((c) => c == 'park'), hasLength(1));
    final gate = park.resumeGate = Completer<void>();
    life(back);
    await pumpEventQueue();
    expect(d.calls, contains('resume'));
    // Away again before the core opened: nothing parks yet, the resume is still on its way
    life(away);
    await pumpEventQueue();
    expect(d.calls.where((c) => c == 'park'), hasLength(1));
    gate.complete();
    for (var i = 0; i < 200 && d.calls.where((c) => c == 'park').length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(d.calls.where((c) => c == 'park'), hasLength(2), reason: 'parked again in the background');
    expect(m.parked, isTrue);
    life(back);
    for (var i = 0; i < 200 && m.parked; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(m.parked, isFalse);
    m.dispose();
  });

  // T-14: the iPhone released the core by itself (a background task expired, or the app was launched in the
  // background and never parked); the app's next return must take the core back although it never parked it.
  test('a core the iPhone released by itself is resumed when the app comes back', () async {
    final d = _daemon();
    final (m, park) = await _phone(d);
    expect(m.parked, isFalse);
    park.released = true;
    d.state = DaemonState.locked;
    await m.resumeNow();
    expect(d.calls, contains('resume'));
    expect(m.parked, isFalse);
    expect(m.phase, Phase.unlocked);
    // Without a release, a return with nothing parked asks nothing
    d.calls.clear();
    await m.resumeNow();
    expect(d.calls, isNot(contains('resume')));
    m.dispose();
  });

  test('a computer parks nothing', () async {
    final d = _daemon();
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await m.connect();
    await m.parkNow();
    expect(m.parked, isFalse);
    expect(d.calls, isNot(contains('park')));
    m.dispose();
  });

  testWidgets('a call answered on the locked phone: the chats say they open when it ends, and open then', (t) async {
    // D-164 as amended 2026-12-06: the core runs without the history during the call; the owner unlocked the app.
    // Negative control (seen failing once): without the line the list showed the contacts with no messages, and the
    // subscription's end at the reopen brought up the lock screen
    final d = _daemon()..historyAfterCall = true;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    await t.runAsync(m.connect);
    await t.pumpWidget(XApp(model: m, home: const Scaffold(body: ContactList())));
    await t.pump();
    final name = d.contactList.first.label;
    expect(find.byKey(const Key('chats-open-after-call')), findsOneWidget);
    expect(find.text(en.chatsOpenAfterCall), findsOneWidget);
    expect(find.text(name), findsNothing);

    // The call ends: the core closes its session (the subscription ends `locked`) and opens again with the history
    d.historyAfterCall = false;
    for (final s in d.dialogs.where((x) => x.request is SubscribeRequest)) {
      s.fail(const XControlException(XErrorCode.locked, 'the node opens with its history'));
    }
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await t.pump();
    expect(m.phase, Phase.unlocked, reason: 'not the lock screen');
    expect(find.byKey(const Key('chats-open-after-call')), findsNothing);
    expect(find.text(name), findsWidgets);
    m.dispose();
  });

  testWidgets('Settings: what notifications show, name and message by default; the choice is kept for the extension',
      (t) async {
    final d = _daemon();
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    final push = _Push(NotifyPreview.content);
    m.attachPush(push);
    await t.runAsync(m.connect);
    await t.pumpWidget(XApp(model: m, home: const Scaffold(body: PhoneSettings(platform: _NoPlatform()))));
    await t.pump();
    await openSettingsCategory(t, 'notifications');
    final choice = find.byKey(const Key('phone-notify-preview'));
    expect(choice, findsOneWidget);
    expect(t.widget<SegmentedButton<NotifyPreview>>(choice).selected, {NotifyPreview.content});
    expect(find.text(en.phoneNotifyPreview), findsOneWidget);
    expect(find.text(en.phoneNotifyPreviewHint), findsOneWidget);
    await t.tap(find.byKey(const Key('phone-notify-name')));
    await t.pump();
    expect(push.saved, [NotifyPreview.name]);
    expect(m.notifyPreview, NotifyPreview.name);
    expect(t.widget<SegmentedButton<NotifyPreview>>(choice).selected, {NotifyPreview.name});
    await t.tap(find.byKey(const Key('phone-notify-nothing')));
    await t.pump();
    expect(push.saved, [NotifyPreview.name, NotifyPreview.nothing]);
    m.dispose();
  });

  testWidgets('Settings: no extension in this build, no notification row', (t) async {
    final d = _daemon();
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
    m.attachPush(_Push(null));
    await t.runAsync(m.connect);
    await t.pumpWidget(XApp(model: m, home: const Scaffold(body: PhoneSettings(platform: _NoPlatform()))));
    await t.pump();
    expect(find.byKey(const Key('phone-notify-preview')), findsNothing);
    expect(find.byKey(const Key('settings-notifications')), findsNothing, reason: 'no page with nothing on it');
    m.dispose();
  });
}

final class _NoPlatform implements PhonePlatform {
  const _NoPlatform();

  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');

  @override
  Future<bool> canScanQr() async => false;

  @override
  Future<String?> scanQr({String prompt = ''}) async => null;

  @override
  Future<String?> pickMedia() async => null;
}
