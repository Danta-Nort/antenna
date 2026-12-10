// SPDX-License-Identifier: AGPL-3.0-only
// The phone app on Android (D-142): the fingerprint wording, a reply from a notification, the background service
// following the keys, notifications without the text, a tapped notification opening its chat, Share → "Send to…",
// and the "Stay connected" switch. The Android side is mocked on its channel; the core is the fake daemon.

import 'dart:async';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/touch_id.dart';
import 'package:antenna_desktop/l10n/app_localizations.dart';
import 'package:antenna_desktop/phone/android_phone.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/pairing/pairing_dialogs.dart';
import 'package:antenna_desktop/ui/pairing/pairing_widgets.dart';
import 'package:antenna_desktop/ui/pairing/sas_view.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';
import '../support/settings_nav.dart';

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');

  @override
  Future<bool> canScanQr() async => true;

  @override
  Future<String?> scanQr({String prompt = ''}) async => null;

  @override
  Future<String?> pickMedia() async => null;
}

const _channel = MethodChannel('antenna/android');

/// The Android side: records every call; `takeShared` and `takeOpened` hand out what a test queued.
final class _Android {
  final calls = <MethodCall>[];
  List<Map<String, String>> shared = [];
  Map<String, String?>? opened;
  bool stay = true;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (c) async {
      calls.add(c);
      switch (c.method) {
        case 'stayConnected':
          return stay;
        case 'takeShared':
          final out = shared;
          shared = [];
          return out;
        case 'takeOpened':
          final out = opened;
          opened = null;
          return out;
        case 'askNotifications':
          return true;
      }
      return null;
    });
  }

  List<MethodCall> named(String m) => [for (final c in calls) if (c.method == m) c];

  /// The Android side calling the Dart side (a notification's Reply, a share arriving).
  Future<Object?> send(String method, [Object? args]) async {
    final done = Completer<Object?>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(MethodCall(method, args)),
      (reply) => done.complete(reply == null ? null : _channel.codec.decodeEnvelope(reply)),
    );
    return done.future;
  }
}

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

AppLocalizations _en() => phoneLocalizations(const Locale('en'), android: true);

Future<(AndroidPhone, _Android)> _phone(AppModel m) async {
  final a = _Android()..install();
  final p = AndroidPhone(m, _en);
  AndroidPhone.instance = p;
  addTearDown(() {
    AndroidPhone.instance = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });
  await p.attach();
  return (p, a);
}

Future<void> _app(WidgetTester t, AppModel m, AndroidPhone p) async {
  t.view.physicalSize = const Size(412, 915);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
    model: m,
    home: PhoneHome(platform: _Platform()),
    notifier: p,
    localizationsDelegates: androidLocalizationsDelegates,
  ));
  await t.pump(const Duration(milliseconds: 300));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Face ID, the iPhone, its Secure Enclave and the window's words have no place on Android. "Fingerprint" does.
  final wrong = RegExp('Face ID|Touch ID|iPhone|Secure Enclave|\\bMac\\b|computer|window|[Dd]aemon');

  test('Android says fingerprint where the iPhone says Face ID, in English and Russian', () {
    for (final l in [_en(), phoneLocalizations(const Locale('ru'), android: true)]) {
      final shown = <String>[
        l.gateCreateBody, l.gateUnlockBody, l.gateLoginBody, l.gateDaemonWithWindow, l.gateDaemonOutlivesWindow,
        l.gateLoginCli, l.touchIdSetting, l.touchIdSettingHint, l.touchIdFingerprintsChanged, l.touchIdUnavailableNow,
        l.touchIdEnrollTitle, l.touchIdEnrollBody, l.touchIdEnrollPassword, l.touchIdEnrollWarning,
        l.touchIdEnrollNoHpke, l.approvalsApproveTouchId, l.gateUnlockTouchId, l.gateSignInTouchId,
        l.touchIdNoteUnavailable, l.touchIdNoteLockout, l.touchIdNoteFingerprints, l.touchIdNoteDue,
        l.touchIdNoteFailed, l.touchIdNoteKeyGone, l.touchIdNoteSlot, l.errChallengeInvalid, l.errProofInvalid,
        l.errOwnerKeyUnknown, l.errSlotInvalid, l.touchIdErrCancelled, l.touchIdErrUnavailable, l.touchIdErrLockout,
        l.touchIdErrInvalidated, l.touchIdErrNotEnrolled, l.touchIdErrFailed, l.ownerTouchIdLine,
        l.touchIdCoversTitle, l.touchIdCovers, l.touchIdCoversPassword,
      ];
      for (final s in shown) {
        expect(s, isNot(matches(wrong)), reason: s);
      }
    }
    expect(_en().approvalsApproveTouchId, 'Approve with fingerprint');
    // The iPhone keeps Face ID.
    expect(phoneLocalizations(const Locale('en')).approvalsApproveTouchId, 'Approve with Face ID');
    expect(androidLocalizationsDelegates.whereType<PhoneLocalizationsDelegate>().single.android, isTrue);
  });

  testWidgets('a reply from a notification goes to that chat; nothing is sent while the keys are locked',
      (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final (_, a) = await _phone(m);
    final before = d.historyMap[emily.linkId]?.length ?? 0;
    expect(await a.send('reply', {'link': emily.linkId, 'agent': null, 'text': 'On my way'}), isTrue);
    expect(m.selectedLinkId, emily.linkId);
    expect(d.historyMap[emily.linkId]!.length, before + 1);
    expect(d.historyMap[emily.linkId]!.last.text, 'On my way');

    expect(await a.send('reply', {'link': 'no-such-link', 'text': 'x'}), isFalse, reason: 'an unknown chat');
    expect(await a.send('reply', {'link': emily.linkId, 'text': '   '}), isFalse, reason: 'an empty reply');
    await m.lock();
    expect(await a.send('reply', {'link': emily.linkId, 'text': 'later'}), isFalse, reason: 'locked');
    expect(d.historyMap[emily.linkId]!.length, before + 1);
  });

  testWidgets('the background service runs while the keys are unlocked and the setting is on', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    final (p, a) = await _phone(m);
    expect(m.phase, Phase.unlocked);
    var bg = a.named('background');
    expect(bg, hasLength(1));
    expect((bg.last.arguments as Map)['on'], isTrue);
    expect((bg.last.arguments as Map)['title'], 'Antenna is connected');
    expect(a.named('askNotifications'), hasLength(1), reason: 'asked once, after the first unlock');

    await m.lock();
    bg = a.named('background');
    expect((bg.last.arguments as Map)['on'], isFalse, reason: 'a locked core receives nothing: no service');

    await p.setStayConnected(false);
    expect((a.named('setStayConnected').single.arguments as Map)['on'], isFalse);
    expect(a.named('background'), hasLength(2), reason: 'still off');
    expect(a.named('askNotifications'), hasLength(1));
  });

  testWidgets('notifications carry the chat, never the text', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    final (p, a) = await _phone(m);
    await p.showChat(title: 'Antenna', body: 'New message in Emily', linkId: emily.linkId, agent: 'claude');
    final n = a.named('notify').single.arguments as Map;
    expect(n['link'], emily.linkId);
    expect(n['agent'], 'claude');
    expect(n['reply'], 'Reply');
    expect(n.keys, isNot(contains('text')));
    await p.show(title: 'Antenna', body: 'An agent asks for approval');
    expect((a.named('notify').last.arguments as Map)['link'], isNull, reason: 'a notice of the app, no chat');
  });

  testWidgets('a tapped notification opens its chat', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    final (_, a) = await _phone(m);
    await _app(t, m, AndroidPhone.instance!);
    a.opened = {'link': emily.linkId, 'agent': null};
    await a.send('openedAvailable');
    await t.pumpAndSettle();
    expect(m.selectedLinkId, emily.linkId);
    expect(find.byType(PhoneChatPage), findsOneWidget);
    expect(find.byType(ChatView), findsOneWidget);
  });

  testWidgets('Share → Antenna: "Send to…", the picked chat opens with the files waiting in its composer', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    final (_, a) = await _phone(m);
    await _app(t, m, AndroidPhone.instance!);
    a.shared = [
      {'path': '/cache/shared/1/report.pdf', 'name': 'report.pdf'},
      {'path': '/cache/shared/1/photo.jpg', 'name': 'photo.jpg'},
    ];
    await a.send('sharedAvailable');
    await t.pumpAndSettle();
    expect(find.text('Send to…'), findsOneWidget);
    expect(find.text('2 files'), findsOneWidget);
    expect(m.stagedOf(emily.linkId), isEmpty, reason: 'nothing waits before a chat is picked');

    await t.tap(find.byKey(Key('contact-${emily.label}')).last);
    await t.pumpAndSettle();
    expect(find.text('Send to…'), findsNothing);
    expect(m.selectedLinkId, emily.linkId);
    expect([for (final s in m.stagedOf(emily.linkId)) s.file.path],
        ['/cache/shared/1/report.pdf', '/cache/shared/1/photo.jpg']);
    expect(find.byType(PhoneChatPage), findsOneWidget);
  });

  testWidgets('Settings: the "Stay connected" switch on Android', (t) async {
    final m = await _model(FakeDaemon(contacts: demoContacts(), history: demoHistory()));
    final (p, a) = await _phone(m);
    await _app(t, m, p);
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await t.pumpAndSettle();
    await openSettingsCategory(t, 'network');
    final sw = find.byKey(const Key('phone-stay-connected'));
    expect(sw, findsOneWidget);
    expect(t.widget<Switch>(sw).value, isTrue);
    await t.tap(sw);
    await t.pumpAndSettle();
    expect(p.stayConnected, isFalse);
    expect(t.widget<Switch>(sw).value, isFalse);
    expect((a.named('background').last.arguments as Map)['on'], isFalse);
  });

  testWidgets('a phone-wide invite puts the QR code above the link, not beside it', (t) async {
    // Seen on the Android emulator: beside the code, the link's column was one letter wide.
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final m = await _model(d);
    final (p, _) = await _phone(m);
    await _app(t, m, p);
    unawaited(showInviteDialog(t.element(find.byType(PhoneHome)), trust: 3));
    await t.pump(const Duration(milliseconds: 300));
    await t.enterText(find.byKey(const Key('invite-label')), 'Alex');
    await t.enterText(find.byKey(const Key('owner-password')), 'correct horse battery');
    await t.tap(find.byKey(const Key('invite-create')));
    await t.pump();
    d.dialogs.last.emit(InviteCreated(
      id: 'inv-31d0',
      link: demoWebLink,
      linkApp: demoAppLink,
      expiresMs: ms(fixedNow.add(const Duration(minutes: 9))),
      trust: 3,
      netMode: 'direct',
    ));
    await t.pump(const Duration(milliseconds: 300));
    final qr = t.getRect(find.byType(QrView));
    final link = t.getRect(find.byType(InviteLinkBox));
    expect(link.top, greaterThanOrEqualTo(qr.bottom), reason: 'below the code');
    expect(link.width, greaterThan(250), reason: 'the link gets the dialog\'s width');
    expect(t.takeException(), isNull);
  });

  testWidgets('the Settings tab reads the biometrics again (a fingerprint set up while the app ran)', (t) async {
    final d = FakeDaemon(contacts: demoContacts(), history: demoHistory());
    final touch = _CountingTouchId();
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow, touchId: touch);
    await m.connect();
    final (p, _) = await _phone(m);
    await _app(t, m, p);
    await t.pump(const Duration(milliseconds: 500));
    final before = touch.statuses;
    await t.tap(find.byKey(const Key('phone-tab-settings')));
    await t.pump(const Duration(milliseconds: 500));
    expect(touch.statuses, greaterThan(before));
  });
}

/// A biometric host that only counts how often the app asks what the phone can do.
final class _CountingTouchId implements TouchIdHost {
  int statuses = 0;

  @override
  bool get supported => true;

  @override
  String dirFor(String socketPath) => '/t';

  @override
  Future<TouchIdStatus> status(String dir) async {
    statuses++;
    return const TouchIdStatus(reason: 'not_enrolled');
  }

  @override
  Future<TouchIdKeys> create(String dir) => throw const TouchIdException(TouchIdFailure.unavailable);

  @override
  Future<String> sign({
    required String dir,
    required String nonce,
    required String request,
    required String reason,
    bool reuse = false,
  }) =>
      throw const TouchIdException(TouchIdFailure.unavailable);

  @override
  Future<void> seal({required String dir, required String slotKey}) async {}

  @override
  Future<String> openSlot({required String dir, required String reason}) =>
      throw const TouchIdException(TouchIdFailure.unavailable);

  @override
  Future<void> delete(String dir) async {}

  @override
  Future<OwnerKeyRecord?> readRecord(String dir) async => null;

  @override
  Future<void> writeRecord(String dir, OwnerKeyRecord record) async {}
}
