// SPDX-License-Identifier: AGPL-3.0-only
// Error reports to Antenna Support (D-183): a failed call, a stuck message, a failed upload or unlock and the app's
// uncaught errors become content-free reports (no text, name, @name, address, key or contact/link ID; an error's type,
// never its message; stack frames without home folders); they wait until Support has accepted and go over the Support
// link; one per signature in 10 minutes; nothing goes with the switch off; Settings → Support has the switch, on by
// default.

import 'package:antenna_desktop/host/touch_id.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/calls.dart';
import 'package:antenna_desktop/state/diagnostics.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/phone/phone_settings.dart';
import 'package:antenna_desktop/ui/settings/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

/// A phone whose Support has accepted, error reports on, and [contacts] besides.
Future<(AppModel, FakeDaemon)> _phone({List<ContactInfo> contacts = const [], bool on = true}) async {
  final d = FakeDaemon(contacts: const [], history: demoHistory(), state: DaemonState.unlocked)
    ..protoVersion = contactsVersion
    ..supportBuilt = true;
  d.contactList = contacts;
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = true
    ..errorReportsOn = on
    ..diagFacts = () async => {'device': 'iPhone17,2', 'os': 'iOS 26.1', 'net': 'cellular'};
  await m.connect();
  await m.ensureSupport();
  // The Support node accepted
  d.contactList = [
    for (final c in d.contactList)
      if (c.username == 'antenna_support') ContactInfo.fromJson({...c.raw, 'state': ContactState.active}) else c,
  ];
  await m.refreshContacts();
  return (m, d);
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  test('a report carries no person: the type of an error, never its message; no home folder in a frame', () {
    final r = diagReport(
      kind: DiagKind.appError,
      code: diagCode(StateError('cannot reach Μαρία at 192.168.1.7')),
      facts: const {'device': 'Μαρίας iPhone', 'os': 'iOS 26.1', 'net': '10.0.0.1'},
      frames: diagFrames(StackTrace.fromString('#0      Foo.bar (package:antenna_desktop/state/x.dart:12:5)\n'
          '#1      main (file:///Users/masha/app/main.dart:3:1)\n'
          '#2      send (package:x/y.dart:1:1 to @masha_k)')),
    );
    expect(r['code'], 'StateError');
    expect(r['device'], 'unknown');
    expect(r['net'], 'unknown');
    expect(r['frames'], ['package:antenna_desktop/state/x.dart 12:5 Foo.bar']);
    expect(r['id'], matches(RegExp(r'^[0-9a-z]{12}$')));
    expect((r['at']! as int) % 60, 0, reason: 'the time is rounded to the minute');
    expect(diagCode(const XControlException('turn_403', 'the relay refused 192.168.1.7')), 'turn_403');
  });

  test('a failed call goes to Support once it accepted, without the contact, and once per signature', () async {
    final (m, d) = await _phone(contacts: [emily]);
    final call = ActiveCall(linkId: emily.linkId, contact: emily.label, outgoing: true, video: true, stage: CallStage.connecting);
    m.onCallEnded(call, 'no_relay');
    m.onCallEnded(call, 'no_relay');
    await _settle();
    expect(d.diagReports, hasLength(1));
    final r = d.diagReports.single;
    expect(r['kind'], DiagKind.callFailed);
    expect(r['code'], 'no_relay');
    expect(r['device'], 'iPhone17,2');
    expect((r['counters']! as Map)['video'], 1);
    final all = '$r';
    expect(all.contains(emily.linkId.substring(0, 8)) || all.contains(emily.label), isFalse);
    // An ordinary end is not a problem
    m.onCallEnded(call, 'declined');
    await _settle();
    expect(d.diagReports, hasLength(1));
  });

  test('nothing goes with the switch off', () async {
    final (m, d) = await _phone(on: false);
    m.reportProblem(DiagKind.uploadFailed, StateError('x'));
    m.onUnlockProblem(const TouchIdException(TouchIdFailure.lockout));
    await _settle();
    expect(d.diagReports, isEmpty);
  });

  test('a report waits while Support has not accepted, and goes once it has', () async {
    final d = FakeDaemon(contacts: const [], history: demoHistory(), state: DaemonState.unlocked)
      ..protoVersion = contactsVersion
      ..supportBuilt = true;
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
      ..phone = true
      ..errorReportsOn = true;
    await m.connect();
    await m.ensureSupport();
    m.onUnlockProblem(const TouchIdException(TouchIdFailure.keyInvalidated));
    m.onUnlockProblem(const TouchIdException(TouchIdFailure.cancelled));
    await _settle();
    expect(d.diagReports, isEmpty, reason: 'Support has not accepted yet');
    d.contactList = [for (final c in d.contactList) ContactInfo.fromJson({...c.raw, 'state': ContactState.active})];
    await m.refreshContacts();
    await m.ensureSupport();
    expect(d.diagReports.map((r) => r['code']), ['touch_id_keyInvalidated'],
        reason: 'the person cancelling Face ID is not a problem');
  });

  testWidgets('Settings → Support has the switch, on by default, and turns reports off', (t) async {
    final (m, _) = await _phone();
    final look = Appearance();
    t.view.physicalSize = const Size(390, 1400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, appearance: look, home: const Scaffold(body: ErrorReportsSetting())));
    await t.pump();
    expect(find.text(en.supportErrorReports), findsOneWidget);
    expect(t.widget<Switch>(find.byKey(const Key('error-reports'))).value, isTrue);
    await t.tap(find.byKey(const Key('error-reports')));
    await t.pump();
    expect(look.sendErrorReports, isFalse);
    expect(m.errorReportsOn, isFalse);
  });

  // The computer sends reports too (main.dart): it has the same switch, in Settings → Help (T-34)
  testWidgets('the computer: Settings → Help has the same switch and turns reports off', (t) async {
    final (m, _) = await _phone();
    m.phone = false;
    final look = Appearance();
    t.view.physicalSize = const Size(1440, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
        XApp(model: m, appearance: look, home: const Scaffold(body: SettingsPage(initialCategory: 'help'))));
    await t.pump();
    expect(find.text(en.supportErrorReports), findsOneWidget);
    expect(find.text(en.supportErrorReportsHint), findsNothing, reason: 'behind the "?", as every computer setting');
    expect(t.widget<Switch>(find.byKey(const Key('error-reports'))).value, isTrue);
    await t.tap(find.byKey(const Key('error-reports')));
    await t.pump();
    expect(look.sendErrorReports, isFalse);
    expect(m.errorReportsOn, isFalse);
  });
}
