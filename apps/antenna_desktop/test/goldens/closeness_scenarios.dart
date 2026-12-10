// SPDX-License-Identifier: AGPL-3.0-only
// Goldens for closeness and the wake signal (x-control/9, CONTROL §42, D-174) at an iPhone's width: the ring of a
// family member's SOS over the app, and the contact card with the closeness levels first (Family chosen).

part of 'scenarios.dart';

const _phoneSize = Size(390, 844);

const _phoneOf = PhonePlatformForShots();

/// The phone app with two people: Anna Kowalski, kept as Family and letting this side wake her, and Emily Carter.
Future<(AppModel, FakeDaemon, ContactInfo)> _closenessModel() async {
  final d = FakeDaemon(contacts: [], history: demoHistory())..protoVersion = contactsVersion;
  final anna = ContactInfo.fromJson({...d.v9Contact('Anna Kowalski', 70).raw, 'closeness': 'family', 'may_ring': true});
  final emilyNow = ContactInfo.fromJson({...d.v9Contact(emilyName, 11).raw, 'closeness': 'normal'});
  d.contactList = [anna, emilyNow];
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d, anna);
}

Future<void> _phoneFrame(WidgetTester t, AppModel m) async {
  XColors.palette = XPalette.light;
  t.view.physicalSize = _phoneSize * shotDpr;
  t.view.devicePixelRatio = shotDpr;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: const PhoneHome(platform: _phoneOf)));
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
}

void _defineClosenessScenarios() {
  _s('101_ring_screen', (t) async {
    const name = '101_ring_screen';
    final (m, _, anna) = await _closenessModel();
    await _phoneFrame(t, m);
    m.handleEvent(RingEvent(RingInfo(
        id: 'a1' * 32,
        contact: anna.label,
        linkId: anna.linkId,
        kind: RingKind.sos,
        ts: fixedNow.millisecondsSinceEpoch,
        receivedMs: fixedNow.millisecondsSinceEpoch)));
    await t.pump();
    expect(find.byKey(const Key('ring-screen')), findsOneWidget);
    await _snap(t, name);
    m.clearCloseness(); // the ring's 5-minute timer
  });

  _s('102_phone_closeness', (t) async {
    const name = '102_phone_closeness';
    final (m, _, anna) = await _closenessModel();
    await m.select(anna.linkId);
    await _phoneFrame(t, m);
    await t.tap(find.byKey(Key('contact-${anna.label}')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('chat-header-name')));
    await t.pumpAndSettle();
    await t.scrollUntilVisible(find.byKey(const Key('closeness-family')), 200,
        scrollable: find.descendant(of: find.byKey(const Key('phone-card')), matching: find.byType(Scrollable)));
    await t.pumpAndSettle();
    await _snap(t, name);
  });
}

/// The phone's OS side in a frame: no camera, no picker.
final class PhonePlatformForShots implements PhonePlatform {
  const PhonePlatformForShots();
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}
