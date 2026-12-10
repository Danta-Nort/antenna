// SPDX-License-Identifier: AGPL-3.0-only
// The phone's in-app camera (#513, Signal's input bar): the camera in the bar and in "+" takes a photo or video into the
// open chat's send review like a picked one (T-29); Cancel stages nothing; a camera that cannot open says why in words (not
// allowed: with Open Settings); the Chats capsule offers the camera next to the library. The channel's codes map to
// those cases. No camera, sound or file system is used: a fake capture stands in for the iPhone's camera screen.

import 'package:antenna_desktop/host/camera_capture.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/phone/camera_attach.dart';
import 'package:antenna_desktop/ui/phone/media_chooser.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/send/send_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fixtures.dart';

final class _Platform implements PhonePlatform {
  int picks = 0;

  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async {
    picks++;
    return '/tmp/antenna-photos/x/IMG_0001.HEIC';
  }
}

/// The camera screen: answers with [path], or throws [problem].
final class _Camera implements CameraCapture {
  _Camera({this.path, this.problem});

  final String? path;
  final CameraProblem? problem;
  int captures = 0;
  int settings = 0;

  @override
  Future<String?> capture() async {
    captures++;
    if (problem != null) throw CameraException(problem!, 'test');
    return path;
  }

  @override
  Future<void> openSettings() async => settings++;
}

const _taken = '/tmp/antenna-camera/0A1B/IMG_20261201_120000.heic';
final _amira = contact('Amira Haddad', 61, trust: 3, presence: 'online');

Finder _key(String k) => find.byKey(Key(k));

/// The phone with Amira's chat open and [camera] as the bar's camera, as the app sets it at start.
Future<AppModel> _open(WidgetTester t, _Camera camera) async {
  final extrasBefore = PhoneComposerExtras.camera;
  final stagingBefore = OutgoingStaging.instance;
  PhoneComposerExtras.camera = (context) => captureAndAttach(context, camera);
  // The taken file is staged as it is (no copy: nothing is read from disk here)
  OutgoingStaging.instance = null;
  addTearDown(() {
    PhoneComposerExtras.camera = extrasBefore;
    OutgoingStaging.instance = stagingBefore;
  });
  final d = FakeDaemon(contacts: [_amira, ...demoContacts()], history: demoHistory());
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform())));
  await t.pump(const Duration(milliseconds: 300));
  await t.tap(_key('contact-${_amira.label}'));
  await t.pumpAndSettle();
  return m;
}

Future<void> _plusCamera(WidgetTester t) async {
  await t.tap(_key('attach'));
  await t.pumpAndSettle();
  expect(_key('composer-plus-camera'), findsOneWidget);
  await t.tap(_key('composer-plus-camera'));
  await t.pumpAndSettle();
}

void main() {
  /// The send review's files (T-29); nothing waits in the composer.
  List<String> reviewed(WidgetTester t, AppModel m) {
    expect(m.stagedOf(_amira.linkId), isEmpty);
    return [for (final i in t.widget<SendReviewPage>(find.byType(SendReviewPage)).review.items) i.source];
  }

  testWidgets('"+" offers the camera, and what it takes opens the send review like a picked photo', (t) async {
    final camera = _Camera(path: _taken);
    final m = await _open(t, camera);
    expect(m.stagedOf(_amira.linkId), isEmpty);
    await _plusCamera(t);
    expect(camera.captures, 1);
    expect(reviewed(t, m), [_taken]);
    expect(find.text('Amira Haddad'), findsWidgets, reason: 'who it goes to');
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('the bar\'s camera button takes a photo into the chat too', (t) async {
    final camera = _Camera(path: _taken);
    final m = await _open(t, camera);
    expect(_key('composer-camera'), findsOneWidget);
    await t.tap(_key('composer-camera'));
    await t.pumpAndSettle();
    expect(reviewed(t, m), [_taken]);
  });

  testWidgets('Cancel stages nothing and says nothing', (t) async {
    final camera = _Camera();
    final m = await _open(t, camera);
    await _plusCamera(t);
    expect(camera.captures, 1);
    expect(m.stagedOf(_amira.linkId), isEmpty);
    expect(find.byType(SnackBar), findsNothing);
    expect(_key('send'), findsNothing);
  });

  testWidgets('no camera here: says so in words, stages nothing', (t) async {
    final m = await _open(t, _Camera(problem: CameraProblem.unavailable));
    await _plusCamera(t);
    expect(m.stagedOf(_amira.linkId), isEmpty);
    expect(_key('camera-unavailable'), findsOneWidget);
    expect(find.text("The camera isn't available on this device."), findsOneWidget);
    expect(find.byType(SnackBarAction), findsNothing);
  });

  testWidgets('not allowed: says where to turn it on, and Open Settings opens the app\'s page', (t) async {
    final camera = _Camera(problem: CameraProblem.denied);
    final m = await _open(t, camera);
    await t.tap(_key('composer-camera'));
    await t.pumpAndSettle();
    expect(m.stagedOf(_amira.linkId), isEmpty);
    expect(_key('camera-denied'), findsOneWidget);
    expect(find.text('Antenna can\'t use the camera. Turn it on in Settings › Antenna › Camera.'),
        findsOneWidget);
    await t.tap(find.widgetWithText(SnackBarAction, 'Open Settings'));
    await t.pumpAndSettle();
    expect(camera.settings, 1);
  });

  testWidgets('a camera that failed: "did not open", nothing staged', (t) async {
    final m = await _open(t, _Camera(problem: CameraProblem.failed));
    await _plusCamera(t);
    expect(m.stagedOf(_amira.linkId), isEmpty);
    expect(find.text('The camera did not open. Try again.'), findsOneWidget);
  });

  group('the Chats capsule', () {
    /// Starts the capsule's choice on a bare screen; its answer, still pending while the sheet is up.
    Future<({Future<List<String>> result})> openCapsule(WidgetTester t, _Platform platform) async {
      final d = FakeDaemon(contacts: demoContacts());
      final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
        ..phone = true;
      await m.connect();
      late BuildContext ctx;
      await t.pumpWidget(XApp(
          model: m,
          home: Scaffold(body: Builder(builder: (c) {
            ctx = c;
            return const SizedBox.expand();
          }))));
      await t.pump();
      final result = cameraOrLibrary(ctx, platform);
      await t.pumpAndSettle();
      return (result: result);
    }

    tearDown(() => CameraCapture.instance = null);

    testWidgets('offers the camera and the library; the camera\'s photo comes back', (t) async {
      final camera = _Camera(path: _taken);
      CameraCapture.instance = camera;
      final platform = _Platform();
      final f = (await openCapsule(t, platform)).result;
      expect(_key('capsule-camera'), findsOneWidget);
      expect(_key('capsule-photos'), findsOneWidget);
      await t.tap(_key('capsule-camera'));
      await t.pumpAndSettle();
      expect(await f, [_taken]);
      expect(camera.captures, 1);
      expect(platform.picks, 0);
    });

    testWidgets('the library row picks from the library', (t) async {
      CameraCapture.instance = _Camera(path: _taken);
      final platform = _Platform();
      final f = (await openCapsule(t, platform)).result;
      await t.tap(_key('capsule-photos'));
      await t.pumpAndSettle();
      expect(await f, ['/tmp/antenna-photos/x/IMG_0001.HEIC']);
      expect(platform.picks, 1);
    });

    testWidgets('the library row picks several photos at once, in the order picked (T-22)', (t) async {
      CameraCapture.instance = _Camera(path: _taken);
      final platform = _Platform();
      final many = ['/tmp/antenna-photos/x/IMG_0003.HEIC', '/tmp/antenna-photos/x/IMG_0001.HEIC'];
      final before = FileChooser.instance;
      FileChooser.instance = PhoneMediaChooser(platform, many: () async => many);
      addTearDown(() => FileChooser.instance = before);
      final f = (await openCapsule(t, platform)).result;
      await t.tap(_key('capsule-photos'));
      await t.pumpAndSettle();
      expect(await f, many);
      expect(platform.picks, 0, reason: 'the one-photo picker is not asked');
    });

    testWidgets('without a camera, the library at once', (t) async {
      final platform = _Platform();
      final f = (await openCapsule(t, platform)).result;
      expect(_key('capsule-camera'), findsNothing);
      expect(await f, ['/tmp/antenna-photos/x/IMG_0001.HEIC']);
      expect(platform.picks, 1);
    });
  });

  group('the camera channel', () {
    const channel = MethodChannel('antenna/camera');
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    void answer(Object? Function() reply) =>
        messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'capture' ? reply() : null);

    Future<Object?> outcome() async {
      try {
        return await const ChannelCameraCapture().capture();
      } on CameraException catch (e) {
        return e.problem;
      }
    }

    test('a path, nil on cancel, and nil while another capture is on screen', () async {
      answer(() => _taken);
      expect(await outcome(), _taken);
      answer(() => null);
      expect(await outcome(), isNull);
      answer(() => throw PlatformException(code: 'busy'));
      expect(await outcome(), isNull);
    });

    test('the iPhone\'s codes in words: unavailable, denied, anything else failed', () async {
      for (final (code, problem) in [
        ('unavailable', CameraProblem.unavailable),
        ('denied', CameraProblem.denied),
        ('failed', CameraProblem.failed),
        ('something_new', CameraProblem.failed),
      ]) {
        answer(() => throw PlatformException(code: code));
        expect(await outcome(), problem, reason: code);
      }
    });

    test('a build without the channel has no camera', () async {
      expect(await outcome(), CameraProblem.unavailable);
    });
  });
}
