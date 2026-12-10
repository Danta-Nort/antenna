// SPDX-License-Identifier: AGPL-3.0-only
// One review screen before sending on the phone (T-29, a tester's report: picked photos went straight into the chat
// with no look, no way to take one out, no crop or drawing and no caption). The class: every way into attaching (the
// library, the camera, Files, the share sheet, the Chats camera capsule, a paste) × every chat that takes files (a
// person's, Support, an agent's chat, a group, Note to Self) opens the same review; a message request takes no files
// at all. Its Send is one album in the order shown with the caption under it, on the sender's and the receiver's side;
// a photo taken out is not sent; ✕ sends nothing and leaves no copy; crop, rotate and drawing change only the copy.
// The iPhone's ways in (T-35): its share extension's hand-over (the inbox in the app group, `antenna/share`) and the
// pasteboard's pictures (the edit menu's Paste, `antenna/clipboard`) are rows of the same table, in every chat.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:antenna_desktop/host/camera_capture.dart';
import 'package:antenna_desktop/host/media_show.dart';
import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/paste.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/phone/android_phone.dart';
import 'package:antenna_desktop/phone/ios_share.dart';
import 'package:antenna_desktop/phone/phone_l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/state/threads.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/chat_media.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/groups/media_many.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:antenna_desktop/ui/phone/camera_attach.dart';
import 'package:antenna_desktop/ui/phone/media_chooser.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:antenna_desktop/ui/phone/photo_strip.dart';
import 'package:antenna_desktop/ui/widgets/sheet_close.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

final class _Platform implements PhonePlatform {
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => null;
}

/// The system's photo picker: hands out [paths] (the test sets them before each pick).
final class _Picker implements MediaManyPicker {
  List<String> paths = const [];
  int picks = 0;
  @override
  Future<List<String>> pickMany() async {
    picks++;
    return paths;
  }
}

/// The camera screen: what it took.
final class _Camera implements CameraCapture {
  _Camera(this.path);
  final String path;
  @override
  Future<String?> capture() async => path;
  @override
  Future<void> openSettings() async {}
}

/// Files' picker and the computer's file dialog.
final class _Files implements FileChooser {
  _Files(this.path);
  final String path;
  @override
  Future<String?> pick(String confirm) async => path;
}

/// The recent photos at the top of "+" (D-219): a tap hands over that photo.
final class _Strip implements PhotoStrip {
  _Strip(this.photo);
  final String photo;
  @override
  Widget build(BuildContext context, {required void Function(Future<List<String>> paths) onPicking}) =>
      TextButton(key: const Key('strip-photo'), onPressed: () => onPicking(Future.value([photo])), child: const Text('1'));
}

/// The clipboard's picture.
final class _Clipboard implements ClipboardImages {
  _Clipboard(this.bytes);
  final Uint8List bytes;
  @override
  Future<Uint8List?> read() async => bytes;
}

/// Android's side of a share (`takeShared`).
const _android = MethodChannel('antenna/android');

/// The iPhone's pasteboard reader (ios/Runner/AntennaPaste.swift) and share inbox (AntennaShareInbox.swift).
const _clip = MethodChannel('antenna/clipboard');
const _share = MethodChannel('antenna/share');

final _support = contact(supportLabel, 73, trust: 2, username: supportUsername);
final _lena = contact('Lena Ortiz', 79,
    trust: 3, peerKind: 'mixed', agents: [PeerAgent(name: 'helper', state: 'active', sinceMs: ms(ago(days: 1)))]);

final en = l10nFor('en');

Finder _key(String k) => find.byKey(Key(k));

/// The iPhone's decoders and player: a poster and a length for any video.
final class _VideoOs implements MediaShow {
  _VideoOs({this.opens = true});

  /// Whether the OS can open the video (a codec it lacks: not).
  final bool opens;
  final played = <String>[];

  @override
  Future<MediaRender> video(String path, {required int maxPixels}) async => opens
      ? MediaRender(bytes: plainPng(64, 36), width: 1920, height: 1080, durationMs: 6000)
      : throw const MediaShowException(MediaShowFailure.unsupported);

  @override
  Future<void> play(String path, {required String title}) async => played.add(path);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory dir;
  late _Picker picker;
  late List<String> photos;
  late String doc;
  late String taken;
  final stagingBefore = OutgoingStaging.instance;
  final chooserBefore = FileChooser.instance;
  final clipboardBefore = ClipboardImages.instance;
  final showBefore = MediaShow.instance;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-review-');
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/outgoing');
    picker = _Picker();
    MediaManyPicker.instance = picker;
    MediaShow.instance = null;
    photos = [
      for (final (i, (w, h)) in [(120, 90), (90, 120), (100, 100)].indexed)
        (File('${dir.path}/picked/IMG_00${i + 1}.png')..createSync(recursive: true)..writeAsBytesSync(plainPng(w, h)))
            .path,
    ];
    picker.paths = photos;
    doc = (File('${dir.path}/picked/report.pdf')..writeAsBytesSync('%PDF-1.4\n%âã\n'.codeUnits)).path;
    taken = (File('${dir.path}/camera/IMG_20261203_120000.png')
          ..createSync(recursive: true)
          ..writeAsBytesSync(plainPng(160, 120)))
        .path;
    PhoneComposerExtras.camera = (context) => captureAndAttach(context, _Camera(taken));
    PhoneComposerExtras.file = (context) => pickAndAttachWith(context, () async => doc);
    FileChooser.instance = _Files(doc);
    ClipboardImages.instance = _Clipboard(plainPng(64, 48));
  });
  tearDown(() {
    MediaManyPicker.instance = null;
    OutgoingStaging.instance = stagingBefore;
    FileChooser.instance = chooserBefore;
    ClipboardImages.instance = clipboardBefore;
    MediaShow.instance = showBefore;
    PhoneComposerExtras.camera = null;
    PhoneComposerExtras.file = null;
    dir.deleteSync(recursive: true);
  });

  /// The copies left in the outgoing folder.
  List<String> copies() {
    final root = Directory('${dir.path}/outgoing');
    if (!root.existsSync()) return const [];
    return [for (final f in root.listSync(recursive: true).whereType<File>()) f.path];
  }

  /// Real work (files, the engine) outside the fake clock, then a few frames.
  /// File work started on the fake clock (a copy's several reads and writes) goes one step per turn: real time and
  /// frames in turns.
  Future<void> settle(WidgetTester t, [int ms = 300]) async {
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms ~/ 6)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// A tap whose work (copies, the daemon's replies, the engine) runs outside the fake clock, then a few frames.
  Future<void> tapReal(WidgetTester t, String key, [int ms = 600]) async {
    await t.runAsync(() async {
      await t.tap(_key(key));
      await Future<void>.delayed(Duration(milliseconds: ms));
    });
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Real work outside the fake clock until [f] is on screen (an edit page decodes its photo first).
  Future<void> waitFor(WidgetTester t, Finder f) async {
    for (var i = 0; i < 50 && f.evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(f, findsWidgets);
  }

  /// An edit page's Done: the copy is drawn outside the fake clock, then the review is back.
  Future<void> done(WidgetTester t, String key) async {
    await tapReal(t, key, 800);
    await waitFor(t, _key('review'));
    await t.pump(const Duration(milliseconds: 500));
    for (var i = 0; i < 10 && find.byKey(Key(key)).evaluate().isNotEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(_key(key), findsNothing, reason: 'back in the review');
  }

  Future<(AppModel, FakeDaemon)> model({void Function(FakeDaemon d)? setUp}) async {
    final d = FakeDaemon(contacts: [...demoContacts(), _support, _lena], history: demoHistory())..shareAsNode = true;
    setUp?.call(d);
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    return (m, d);
  }

  Future<void> app(WidgetTester t, AppModel m, Widget home) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(XApp(model: m, home: home));
    await t.pump(const Duration(milliseconds: 300));
  }

  /// [c]'s chat open on the phone ([thread]: an agent's chat), its composer at the bottom.
  Future<(AppModel, FakeDaemon)> chat(WidgetTester t, ContactInfo c, {ThreadKey thread = ThreadKey.person}) async {
    final (m, d) = await model();
    await m.select(c.linkId, chat: thread);
    m.showThread(c.linkId, thread);
    await app(t, m, const Scaffold(body: ChatView(header: false)));
    return (m, d);
  }

  /// The review is up over [count] files, for [to].
  void reviewShows(WidgetTester t, int count, String to) {
    expect(_key('review'), findsOneWidget, reason: 'the send review opens');
    final shown = [
      for (final e in find.byWidgetPredicate((w) => '${w.key}'.contains("'review-thumb-")).evaluate()) e.widget.key,
    ];
    expect(shown, hasLength(count), reason: 'every file in the strip');
    expect(t.widget<Text>(_key('review-recipient')).data, contains(to), reason: 'who it goes to, top right');
  }

  /// A picture the iPhone's Runner read from the pasteboard: a copy of its own in the outgoing folder.
  String pastedCopy() => OutgoingStaging.instance!.stageBytes(plainPng(64, 48), 'image-2026-12-04-153000.png')!.path;

  /// The iPhone's pasteboard over a fake Runner: it holds a picture and no text, and reads a fresh copy of it.
  Future<void> iosClipboard(WidgetTester t) async {
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_clip, (c) async => switch (c.method) {
          'hasFiles' => true,
          'files' => [pastedCopy()],
          _ => null,
        });
    final reader = ClipboardFiles(channel: _clip);
    ClipboardFiles.instance = reader;
    await reader.attach();
    addTearDown(() {
      reader.detach();
      ClipboardFiles.instance = null;
      messenger.setMockMethodCallHandler(_clip, null);
    });
  }

  /// The edit menu's Paste in [field] on the iPhone: the Runner reads the pasteboard and hands the copy over.
  Future<void> menuPaste(WidgetTester t, Finder field) async {
    await iosClipboard(t);
    await t.tap(field);
    await t.pump();
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        _clip.name,
        _clip.codec.encodeMethodCall(MethodCall('pasted', {
          'paths': [pastedCopy()],
        })),
        (_) {});
  }

  /// The iPhone's recent photos in the sheet [button] opens (D-219): a tap on the first one.
  Future<void> stripPick(WidgetTester t, String button) async {
    PhoneComposerExtras.photoStrip = _Strip(photos.first);
    addTearDown(() => PhoneComposerExtras.photoStrip = null);
    await t.tap(_key(button));
    await t.pumpAndSettle();
    await t.tap(_key('strip-photo'));
  }

  // The ways into attaching in a contact's chat (a person's, Support, an agent's): each opens the review.
  final ways = <String, Future<void> Function(WidgetTester t)>{
    'the library': (t) async {
      await t.tap(_key('attach'));
      await t.pumpAndSettle();
      await t.tap(_key('composer-plus-photos'));
    },
    'the recent photos in "+"': (t) => stripPick(t, 'attach'),
    'the camera': (t) async => t.tap(_key('composer-camera')),
    'Files': (t) async {
      await t.tap(_key('attach'));
      await t.pumpAndSettle();
      await t.tap(_key('composer-plus-file'));
    },
    'a paste': (t) async {
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        if (c.method == 'Clipboard.hasStrings') return {'value': false};
        return null;
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      Actions.invoke(t.element(find.byType(EditableText)), const PasteTextIntent(SelectionChangedCause.keyboard));
    },
    'the iPhone\'s edit menu Paste': (t) => menuPaste(t, _key('composer')),
    'Paste in the field\'s menu for a copied photo': (t) async {
      await iosClipboard(t);
      await t.tap(_key('composer'));
      await t.pump();
      t.state<EditableTextState>(find.byType(EditableText)).showToolbar();
      await t.pump();
      await t.tap(find.text('Paste'));
    },
  };
  final counts = {
    'the library': 3,
    'the recent photos in "+"': 1,
    'the camera': 1,
    'Files': 1,
    'a paste': 1,
    'the iPhone\'s edit menu Paste': 1,
    'Paste in the field\'s menu for a copied photo': 1,
  };

  for (final (where, c, thread, to) in [
    ('a person\'s chat', emily, ThreadKey.person, emilyName),
    ('Support', _support, ThreadKey.person, 'Antenna Support'),
    ('an agent\'s chat', _lena, const ThreadKey.agent('helper'), 'helper'),
  ]) {
    for (final way in ways.keys) {
      testWidgets('$way in $where opens the send review, and nothing goes before its Send', (t) async {
        final (m, d) = await chat(t, c, thread: thread);
        await ways[way]!(t);
        await t.pump();
        await settle(t);
        await t.pumpAndSettle();
        reviewShows(t, counts[way]!, to);
        expect(d.shared, isEmpty, reason: 'nothing sent yet');
        expect(m.stagedOf(c.linkId), isEmpty, reason: 'nothing waits in the composer');
      });
    }
  }

  testWidgets('a group\'s photos open the send review', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    await m.refreshGroups();
    await app(t, m, Scaffold(body: GroupChatView(demoGroupId(1))));
    await t.tap(_key('group-attach'));
    await settle(t);
    await t.pumpAndSettle();
    reviewShows(t, 3, 'Family');
    expect(d.groupFileSends, isEmpty, reason: 'nothing sent yet');
  });

  testWidgets('the recent photos in a group\'s photo button open the send review', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    await m.refreshGroups();
    await app(t, m, Scaffold(body: GroupChatView(demoGroupId(1))));
    await stripPick(t, 'group-attach');
    await settle(t);
    await t.pumpAndSettle();
    reviewShows(t, 1, 'Family');
    expect(d.groupFileSends, isEmpty, reason: 'nothing sent yet');
  });

  testWidgets('the iPhone\'s Paste in a group opens the send review', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    await m.refreshGroups();
    await app(t, m, Scaffold(body: GroupChatView(demoGroupId(1))));
    await menuPaste(t, _key('group-input'));
    await settle(t);
    await t.pumpAndSettle();
    reviewShows(t, 1, 'Family');
    expect(d.groupFileSends, isEmpty, reason: 'nothing sent yet');
  });

  testWidgets('the iPhone\'s Paste in Note to Self opens the send review', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    await m.refreshNotes();
    await app(t, m, const Scaffold(body: NotesChatView()));
    await menuPaste(t, _key('notes-input'));
    await settle(t);
    await t.pumpAndSettle();
    reviewShows(t, 1, en.notesTitle);
    expect(d.noteFileSends, isEmpty, reason: 'nothing saved yet');
  });

  testWidgets('a paste with no chat field in focus takes nothing and leaves no copy', (t) async {
    final (m, d) = await chat(t, emily);
    await iosClipboard(t);
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pump();
    final p = pastedCopy();
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        _clip.name,
        _clip.codec.encodeMethodCall(MethodCall('pasted', {
          'paths': [p, '${dir.path}/picked/IMG_001.png'],
        })),
        (_) {});
    await settle(t);
    expect(_key('review'), findsNothing);
    expect(copies(), isEmpty, reason: 'the copy is deleted');
    expect(File(photos.first).existsSync(), isTrue, reason: 'a path outside the outgoing folder is never touched');
    expect(d.shared, isEmpty);
    expect(m.stagedOf(emily.linkId), isEmpty);
  });

  testWidgets('the recent photos in Note to Self\'s photo button open the send review', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    await m.refreshNotes();
    await app(t, m, const Scaffold(body: NotesChatView()));
    await stripPick(t, 'notes-photos');
    await settle(t);
    await t.pumpAndSettle();
    reviewShows(t, 1, en.notesTitle);
    expect(d.noteFileSends, isEmpty, reason: 'nothing saved yet');
  });

  for (final (way, button, count) in [('the library', 'notes-photos', 3), ('Files', 'notes-attach', 1)]) {
    testWidgets('$way in Note to Self opens the send review', (t) async {
      final (m, d) = await model(setUp: (d) => d
        ..protoVersion = 9
        ..supportBuilt = true
        ..notesEnabled = true);
      await m.refreshNotes();
      await app(t, m, const Scaffold(body: NotesChatView()));
      await t.tap(_key(button));
      await settle(t);
      await t.pumpAndSettle();
      reviewShows(t, count, en.notesTitle);
      expect(d.noteFileSends, isEmpty, reason: 'nothing saved yet');
    });
  }

  testWidgets('a message request takes no files: its chat has nothing to attach with', (t) async {
    final (m, _) = await model(setUp: (d) => d
      ..protoVersion = contactsVersion
      ..pendingContacts.add(PendingInfo(
          id: 'p1',
          contact: 'Sam Lee',
          trust: 2,
          createdMs: fixedNow.millisecondsSinceEpoch,
          nextMs: fixedNow.millisecondsSinceEpoch + 30000,
          expiresMs: fixedNow.add(const Duration(days: 7)).millisecondsSinceEpoch)));
    await m.refreshContacts();
    await app(t, m, PhoneHome(platform: _Platform()));
    await t.tap(_key('pending-p1'));
    await t.pumpAndSettle();
    expect(_key('pending-chat'), findsOneWidget);
    expect(_key('attach'), findsNothing, reason: 'text only until it is a link (CONTACTS §6.4)');
    expect(_key('composer-camera'), findsNothing);
  });

  group('the share sheet and the Chats camera capsule', () {
    late List<Map<String, String>> shared;
    setUp(() {
      shared = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_android, (c) async {
        switch (c.method) {
          case 'takeShared':
            final out = shared;
            shared = [];
            return out;
          case 'stayConnected' || 'askNotifications':
            return true;
        }
        return null;
      });
    });
    tearDown(() {
      AndroidPhone.instance = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_android, null);
    });

    Future<void> share(WidgetTester t, AppModel m) async {
      final p = AndroidPhone(m, () => phoneLocalizations(const Locale('en'), android: true));
      AndroidPhone.instance = p;
      await p.attach();
      t.view.physicalSize = const Size(412, 915);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(XApp(model: m, home: PhoneHome(platform: _Platform()), notifier: p));
      await t.pump(const Duration(milliseconds: 300));
      shared = [for (final p in photos) {'path': p, 'name': p.split('/').last}];
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
          _android.name, _android.codec.encodeMethodCall(const MethodCall('sharedAvailable')), (_) {});
      await t.pumpAndSettle();
      expect(find.text('Send to…'), findsOneWidget);
    }

    for (final (where, c, to) in [('a person', emily, emilyName), ('Support', _support, 'Antenna Support')]) {
      testWidgets('Share → Antenna → $where opens the send review in that chat', (t) async {
        final (m, d) = await model();
        await share(t, m);
        await t.tap(find.byKey(Key('contact-${c.label}')).last);
        await settle(t);
        await t.pumpAndSettle();
        reviewShows(t, 3, to);
        expect(d.shared, isEmpty);
        expect(m.stagedOf(c.linkId), isEmpty);
      });
    }

    testWidgets('Share → Antenna → a group opens the send review, not a dialog', (t) async {
      final (m, d) = await model(setUp: (d) => d
        ..protoVersion = 8
        ..groupList.add(demoFamily()));
      await m.refreshGroups();
      await share(t, m);
      await t.tap(find.byKey(const Key('group-Family')).last);
      await settle(t);
      await t.pumpAndSettle();
      reviewShows(t, 3, 'Family');
      expect(d.groupFileSends, isEmpty);
    });

    testWidgets('the Chats camera capsule → Photos → a chat opens the send review', (t) async {
      final (m, d) = await model();
      CameraCapture.instance = _Camera(taken);
      // The phone app's chooser picks several from the library
      FileChooser.instance = PhoneMediaChooser(_Platform(), many: () async => photos);
      addTearDown(() => CameraCapture.instance = null);
      await app(t, m, PhoneHome(platform: _Platform()));
      await t.tap(_key('phone-camera'));
      await t.pumpAndSettle();
      await t.tap(_key('capsule-photos'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(Key('contact-${emily.label}')).last);
      await settle(t);
      await t.pumpAndSettle();
      reviewShows(t, 3, emilyName);
      expect(d.shared, isEmpty);
    });
  });

  /// The review over the three photos in Emily's chat.
  Future<(AppModel, FakeDaemon)> reviewing(WidgetTester t) async {
    final (m, d) = await chat(t, emily);
    await t.tap(_key('attach'));
    await t.pumpAndSettle();
    await t.tap(_key('composer-plus-photos'));
    await settle(t);
    await t.pumpAndSettle();
    expect(_key('review'), findsOneWidget);
    return (m, d);
  }

  /// Send, then each offer's event and the caption, as the node reports them.
  Future<void> send(WidgetTester t, AppModel m, FakeDaemon d) async {
    await tapReal(t, 'review-send', 1000);
    await settle(t, 600);
    for (final h in d.historyMap[emily.linkId]!.where((h) => h.kind == 'file')) {
      m.handleEvent(MessageEvent(contact: emily.label, linkId: emily.linkId, message: h));
    }
    await settle(t, 600);
    await t.pump(const Duration(milliseconds: 500));
  }

  group('Share → Antenna on the iPhone', () {
    late Directory inbox;
    late List<Map<String, String>> waiting;
    setUp(() {
      inbox = Directory('${dir.path}/group/Antenna/share-inbox')..createSync(recursive: true);
      waiting = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_share, (c) async {
        if (c.method != 'take') return null;
        final out = waiting;
        waiting = [];
        return {'root': inbox.path, 'items': out};
      });
    });
    tearDown(() {
      IosShareInbox.instance?.dispose();
      IosShareInbox.instance = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_share, null);
    });

    /// What the extension leaves: one finished share with a copy of each of [paths], in order.
    void put(List<String> paths) {
      final share = Directory('${inbox.path}/1796398200000-3f2a')..createSync();
      for (final (i, p) in paths.indexed) {
        final name = p.split('/').last;
        final f = File('${share.path}/$i/$name')..createSync(recursive: true);
        f.writeAsBytesSync(File(p).readAsBytesSync());
        waiting.add({'path': f.path, 'name': name, 'share': share.path});
      }
    }

    /// The extension opened the app (`antenna://share`): the chat list asks where the files go.
    Future<void> handOver(WidgetTester t, AppModel m) async {
      final p = IosShareInbox(channel: _share);
      IosShareInbox.instance = p;
      await app(t, m, PhoneHome(platform: _Platform()));
      await p.attach();
      put(photos);
      await t.binding.defaultBinaryMessenger
          .handlePlatformMessage(_share.name, _share.codec.encodeMethodCall(const MethodCall('sharedAvailable')), (_) {});
      await t.pumpAndSettle();
      expect(find.text('Send to…'), findsOneWidget);
      expect(inbox.listSync(), isEmpty, reason: 'the app took the share over: nothing stays in the app group');
    }

    for (final (where, c, to) in [('a person', emily, emilyName), ('Support', _support, 'Antenna Support')]) {
      testWidgets('Share → Antenna on the iPhone → $where opens the send review in that chat', (t) async {
        final (m, d) = await model();
        await handOver(t, m);
        await t.tap(find.byKey(Key('contact-${c.label}')).last);
        await settle(t);
        await t.pumpAndSettle();
        reviewShows(t, 3, to);
        expect(d.shared, isEmpty);
        expect(m.stagedOf(c.linkId), isEmpty);
      });
    }

    testWidgets('Share → Antenna on the iPhone → a group opens the send review', (t) async {
      final (m, d) = await model(setUp: (d) => d
        ..protoVersion = 8
        ..groupList.add(demoFamily()));
      await m.refreshGroups();
      await handOver(t, m);
      await t.tap(find.byKey(const Key('group-Family')).last);
      await settle(t);
      await t.pumpAndSettle();
      reviewShows(t, 3, 'Family');
      expect(d.groupFileSends, isEmpty);
    });

    testWidgets('the shared photos go as one album in the order shared, and no copy stays', (t) async {
      final (m, d) = await model();
      await handOver(t, m);
      await t.tap(find.byKey(Key('contact-${emily.label}')).last);
      await settle(t);
      await t.pumpAndSettle();
      await t.enterText(_key('review-caption'), 'From the trip');
      await send(t, m, d);
      expect(d.shared.map((p) => p.split('/').last), ['IMG_001.png', 'IMG_002.png', 'IMG_003.png']);
      expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album');
      expect(find.descendant(of: _key('album-caption'), matching: find.text('From the trip')), findsOneWidget);
      expect(copies(), isEmpty, reason: 'every copy is gone once sent');
      expect(inbox.listSync(), isEmpty);
    });

    testWidgets('closing "Send to…" or the review sends nothing and leaves no copy', (t) async {
      final (m, d) = await model();
      await handOver(t, m);
      expect(copies(), hasLength(3), reason: 'the files moved into the outgoing folder');
      await t.tap(find.byType(SheetCloseButton));
      await t.pumpAndSettle();
      expect(find.text('Send to…'), findsNothing);
      expect(copies(), isEmpty, reason: 'no chat picked: the copies are deleted');
      // Once more, and ✕ in the review this time
      put(photos);
      await t.binding.defaultBinaryMessenger
          .handlePlatformMessage(_share.name, _share.codec.encodeMethodCall(const MethodCall('sharedAvailable')), (_) {});
      await t.pumpAndSettle();
      await t.tap(find.byKey(Key('contact-${emily.label}')).last);
      await settle(t);
      await t.pumpAndSettle();
      await t.tap(_key('review-close'));
      await t.pumpAndSettle();
      expect(d.shared, isEmpty);
      expect(copies(), isEmpty, reason: '✕ deletes them');
      expect(inbox.listSync(), isEmpty);
      for (final p in photos) {
        expect(File(p).existsSync(), isTrue, reason: 'the other app\'s files are never touched');
      }
    });

    testWidgets('the inbox hands over only what is inside it', (t) async {
      final p = IosShareInbox(channel: _share);
      waiting = [
        {'path': photos.first, 'name': 'IMG_001.png', 'share': '${dir.path}/picked'},
        {'path': '${inbox.path}/../x/0/a.png', 'name': 'a.png', 'share': '${inbox.path}/../x'},
      ];
      await p.pull();
      expect(p.takeShared(), isEmpty);
      expect(File(photos.first).existsSync(), isTrue, reason: 'a path outside the inbox is neither taken nor deleted');
      p.dispose();
    });
  });

  testWidgets('a video is its first frame, Play and its length, never its file name as a headline', (t) async {
    final os = _VideoOs();
    MediaShow.instance = os;
    final mov = [0, 0, 0, 20, ...'ftypqt  '.codeUnits, 0, 0, 2, 0, ...'qt  '.codeUnits, ...List.filled(64, 7)];
    final video = (File('${dir.path}/picked/IMG_9001.MOV')..writeAsBytesSync(mov)).path;
    picker.paths = [video, photos.first];
    await reviewing(t);
    await settle(t);
    await t.pumpAndSettle();
    expect(_key('review-video-play-stage'), findsOneWidget, reason: 'its first frame with Play');
    expect(_key('review-video-length-stage'), findsOneWidget);
    expect(find.text('IMG_9001.MOV'), findsNothing, reason: 'no file name as its headline');
    expect(_key('review-video-thumb'), findsOneWidget, reason: 'its frame in the strip');
    await t.tap(_key('review-video-play-stage'));
    await t.pump();
    expect(os.played, hasLength(1), reason: 'a tap plays it before it goes');
  });

  testWidgets('a video the OS cannot open is said by its title, not its file name (D-220)', (t) async {
    MediaShow.instance = _VideoOs(opens: false);
    final mov = [0, 0, 0, 20, ...'ftypqt  '.codeUnits, 0, 0, 2, 0, ...'qt  '.codeUnits, ...List.filled(64, 7)];
    final video = (File('${dir.path}/picked/Beach walk.MOV')..writeAsBytesSync(mov)).path;
    picker.paths = [video, photos.first];
    await reviewing(t);
    await settle(t);
    await t.pumpAndSettle();
    expect(_key('review-video-play-stage'), findsNothing);
    expect(find.text('Beach walk'), findsOneWidget, reason: 'its title');
    expect(find.text('Beach walk.MOV'), findsNothing, reason: 'never its format as the headline');
  });

  testWidgets('Send is one album in the order shown with the caption under it; a photo taken out is not sent',
      (t) async {
    final (m, d) = await reviewing(t);
    // The second one is taken out: shown, then its trash
    await t.tap(_key('review-thumb-review-2'));
    await t.pumpAndSettle();
    await t.tap(_key('review-remove'));
    await t.pumpAndSettle();
    await t.enterText(_key('review-caption'), 'Our trip to the lake');
    await send(t, m, d);

    expect(_key('review'), findsNothing, reason: 'Send closes the review');
    expect(d.shared.map((p) => p.split('/').last), ['IMG_001.png', 'IMG_003.png'], reason: 'N−1, in order');
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one album');
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).files.map((f) => f.name), ['IMG_001.png', 'IMG_003.png']);
    expect(find.descendant(of: _key('album-caption'), matching: find.text('Our trip to the lake')), findsOneWidget,
        reason: 'the caption under the album, on the sender');
    expect(copies(), isEmpty, reason: 'every copy is gone once sent');
  });

  /// [n] photos picked at once, in their order.
  List<String> many(int n) => [
        for (var i = 0; i < n; i++)
          (File('${dir.path}/many/IMG_${2000 + i}.png')
                ..createSync(recursive: true)
                ..writeAsBytesSync(plainPng(40, 30)))
              .path,
      ];

  /// How many files the review's strip holds (its "+" is not one of them).
  int inStrip(WidgetTester t) =>
      (t.widget<ListView>(_key('review-strip')).childrenDelegate as SliverChildListDelegate)
          .children
          .whereType<Padding>()
          .length;

  // One multi-select is one album, any count up to the picker's (D-228)
  testWidgets('one pick of 45 is one review and, sent, one album of 45 in the order picked', (t) async {
    final picked = many(45);
    picker.paths = picked;
    final (m, d) = await reviewing(t);
    expect(inStrip(t), 45, reason: 'all 45 in the review');
    expect(_key('review-limit'), findsNothing, reason: 'nothing was left out');
    await tapReal(t, 'review-send', 1000);
    for (var i = 0; i < 60 && d.shared.length < 45; i++) {
      await settle(t, 300);
    }
    expect(d.shared.map((p) => p.split('/').last), [for (final p in picked) p.split('/').last],
        reason: 'all 45 went, in the order picked');
    for (final h in d.historyMap[emily.linkId]!.where((h) => h.kind == 'file')) {
      m.handleEvent(MessageEvent(contact: emily.label, linkId: emily.linkId, message: h));
    }
    await settle(t, 600);
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'one bubble on the sender');
    expect(t.widget<ChatAlbum>(find.byType(ChatAlbum)).files.map((f) => f.name), [
      for (final p in picked) p.split('/').last,
    ]);
    expect(find.text('+36'), findsOneWidget, reason: 'nine tiles, the last with the photos not drawn');
  });

  testWidgets('one pick of 101: the review takes the first 100 and says it refused the 101st', (t) async {
    picker.paths = many(101);
    await reviewing(t);
    expect(inStrip(t), 100, reason: 'one album: the first 100, in order');
    expect(find.descendant(of: _key('review-limit'), matching: find.text(en.reviewLimit(100))), findsOneWidget,
        reason: 'the 101st is refused, and the review says so');
  });

  testWidgets('45 picked, then 60 added with "+": the review takes 100 and says so', (t) async {
    picker.paths = many(45);
    await reviewing(t);
    expect(inStrip(t), 45);
    expect(_key('review-limit'), findsNothing);
    picker.paths = many(60);
    await t.scrollUntilVisible(_key('review-add'), 300,
        scrollable: find.descendant(of: _key('review-strip'), matching: find.byType(Scrollable)));
    await t.ensureVisible(_key('review-add'));
    await t.pump();
    await tapReal(t, 'review-add');
    await t.pump(const Duration(milliseconds: 300));
    expect(picker.picks, 2, reason: '"+" opened the picker again');
    expect(inStrip(t), 100);
    expect(find.descendant(of: _key('review-limit'), matching: find.text(en.reviewLimit(100))), findsOneWidget);
  });

  testWidgets('the caption arrives under the album on the receiver; a later text is not a caption', (t) async {
    final (m, d) = await model();
    final at = ms(ago(minutes: 10));
    final items = <HistoryItem>[];
    for (var i = 0; i < 3; i++) {
      final id = hex(0xCA0 + i, 32), message = hex(0xCB0 + i);
      d.fileMap[id] = FileInfo(
          id: id,
          contact: emily.label,
          linkId: emily.linkId,
          direction: 'in',
          name: 'IMG_10$i.png',
          size: 100,
          blake3: hex(0xB3 + i),
          senderMime: 'image/png',
          mime: 'image/png',
          verdict: 'clean',
          state: 'accepted',
          messageId: message,
          createdMs: at + i * 1000);
      d.previewMap[id] = FilePreview(kind: 'image', imagesPng: [plainPng(40, 30)]);
      items.add(HistoryItem(
          seq: 900 + i,
          id: message,
          direction: 'in',
          kind: 'file',
          text: 'file: IMG_10$i.png (100 bytes, image/png, blake3 ${hex(0xB3 + i, 16)})',
          ts: at + i * 1000,
          localMs: at + i * 1000,
          lamport: 900 + i,
          status: 'delivered'));
    }
    items
      ..add(HistoryItem(
          seq: 903,
          id: hex(0xCC0),
          direction: 'in',
          kind: 'text',
          text: 'Our trip to the lake',
          ts: at + 4000,
          localMs: at + 4000,
          lamport: 903,
          status: 'delivered'))
      ..add(HistoryItem(
          seq: 904,
          id: hex(0xCC1),
          direction: 'in',
          kind: 'text',
          text: 'And dinner after',
          ts: at + 300000,
          localMs: at + 300000,
          lamport: 904,
          status: 'delivered'));
    d.historyMap[emily.linkId] = items;
    await m.refreshFiles();
    await m.select(emily.linkId);
    await app(t, m, const Scaffold(body: ChatView(header: false)));
    await settle(t);
    expect(find.byType(ChatAlbum), findsOneWidget);
    expect(find.descendant(of: _key('album-caption'), matching: find.text('Our trip to the lake')), findsOneWidget,
        reason: 'the caption under the album');
    expect(find.text('And dinner after'), findsOneWidget);
    expect(find.descendant(of: _key('album-caption'), matching: find.text('And dinner after')), findsNothing,
        reason: 'five minutes later: a message of its own');
  });

  testWidgets('✕ sends nothing and leaves no copy, an edited photo and a pasted picture included', (t) async {
    final (m, d) = await reviewing(t);
    await t.tap(_key('review-crop'));
    await t.pump(const Duration(milliseconds: 500));
    await waitFor(t, find.descendant(of: _key('crop-page'), matching: find.byType(RawImage)));
    await t.tap(_key('crop-rotate'));
    await t.pump();
    await done(t, 'crop-done');
    expect(copies(), hasLength(1), reason: 'the edit is a copy');
    await t.tap(_key('review-close'));
    await t.pumpAndSettle();
    expect(_key('review'), findsNothing);
    expect(d.shared, isEmpty, reason: 'nothing sent');
    expect(m.stagedOf(emily.linkId), isEmpty, reason: 'nothing waits in the composer');
    expect(copies(), isEmpty, reason: 'no copy stays');
    for (final p in photos) {
      expect(File(p).existsSync(), isTrue, reason: 'the picked files are untouched');
    }
  });

  testWidgets('crop and rotate change only the copy that is sent, never the picked photo', (t) async {
    final (m, d) = await reviewing(t);
    final before = File(photos.first).readAsBytesSync();
    await t.tap(_key('review-crop'));
    await t.pump(const Duration(milliseconds: 500));
    await waitFor(t, find.descendant(of: _key('crop-page'), matching: find.byType(RawImage)));
    expect(_key('crop-page'), findsOneWidget);
    await t.tap(_key('crop-rotate'));
    await t.pump();
    // The frame's right half: the bottom-right corner dragged to the middle
    final area = t.getRect(_key('crop-image'));
    final g = await t.startGesture(area.bottomRight - const Offset(2, 2));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(Offset(-area.width / 20, 0));
      await t.pump();
    }
    await g.up();
    await done(t, 'crop-done');
    expect(File(photos.first).readAsBytesSync(), before, reason: 'the picked photo is never written');
    await send(t, m, d);

    final sent = d.shared.first;
    expect(sent, isNot(photos.first), reason: 'the edited copy goes');
    expect(sent.split('/').last, 'IMG_001.png');
    final bytes = d.sharedContent[sent]!;
    final size = await t.runAsync(() async {
      final codec = await ui.instantiateImageCodec(Uint8List.fromList(bytes));
      final img = (await codec.getNextFrame()).image;
      return (img.width, img.height);
    });
    // 120 × 90 turned a quarter is 90 × 120; then half of its width cut away
    expect(size!.$2, inInclusiveRange(118, 120), reason: 'turned: the height is the photo\'s width');
    expect(size.$1, inInclusiveRange(40, 50), reason: 'cut to about half of the turned width');
    expect(d.shared.skip(1).map((p) => p.split('/').last), ['IMG_002.png', 'IMG_003.png'], reason: 'the others as picked');
  });

  testWidgets('drawing changes only the copy that is sent', (t) async {
    final (m, d) = await reviewing(t);
    final before = File(photos.first).readAsBytesSync();
    await t.tap(_key('review-draw'));
    await t.pump(const Duration(milliseconds: 500));
    await waitFor(t, find.descendant(of: _key('markup-page'), matching: find.byType(RawImage)));
    await t.tap(_key('markup-color-2'));
    final c = t.getCenter(_key('markup-area'));
    final g = await t.startGesture(c - const Offset(30, 0));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(10, 4));
      await t.pump();
    }
    await g.up();
    await done(t, 'markup-done');
    expect(File(photos.first).readAsBytesSync(), before, reason: 'the picked photo is never written');
    await send(t, m, d);
    final sent = d.shared.first;
    expect(sent, isNot(photos.first));
    expect(d.sharedContent[sent], isNot(before), reason: 'the drawing is in the copy');
  });

  testWidgets('a group\'s Send is one album with the caption under it', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 8
      ..groupList.add(demoFamily()));
    await m.refreshGroups();
    await app(t, m, Scaffold(body: GroupChatView(demoGroupId(1))));
    await t.tap(_key('group-attach'));
    await settle(t);
    await t.pumpAndSettle();
    await t.enterText(_key('review-caption'), 'Grandma\'s garden');
    await tapReal(t, 'review-send', 1000);
    await settle(t, 600);
    expect(d.groupFileSends.map((r) => r.path.split('/').last), ['IMG_001.png', 'IMG_002.png', 'IMG_003.png']);
    final lines = d.groupLinesMap[demoGroupId(1)]!;
    expect(lines.last.kind, 'text', reason: 'the caption right after the photos');
    expect(lines.last.text, 'Grandma\'s garden');
    expect(find.descendant(of: _key('album-caption'), matching: find.text('Grandma\'s garden')), findsOneWidget);
  });

  testWidgets('Note to Self\'s Send saves the photos with the caption under them', (t) async {
    final (m, d) = await model(setUp: (d) => d
      ..protoVersion = 9
      ..supportBuilt = true
      ..notesEnabled = true);
    await m.refreshNotes();
    await app(t, m, const Scaffold(body: NotesChatView()));
    await t.tap(_key('notes-photos'));
    await settle(t);
    await t.pumpAndSettle();
    await t.enterText(_key('review-caption'), 'Receipts');
    await tapReal(t, 'review-send', 1000);
    await settle(t, 600);
    expect(d.noteFileSends.map((r) => r.path.split('/').last), ['IMG_001.png', 'IMG_002.png', 'IMG_003.png']);
    expect(d.noteList.last.text, 'Receipts');
    expect(find.descendant(of: _key('album-caption'), matching: find.text('Receipts')), findsOneWidget);
  });

  testWidgets('the computer keeps its composer chips: the paperclip stages, no review', (t) async {
    final (m, d) = await model();
    m.phone = false;
    await m.select(emily.linkId);
    FileChooser.instance = _Files(photos.first);
    MediaManyPicker.instance = null;
    await app(t, m, const Scaffold(body: ChatView(header: false)));
    await tapReal(t, 'attach');
    expect(_key('review'), findsNothing);
    expect(m.stagedOf(emily.linkId), hasLength(1));
    expect(d.shared, isEmpty);
  });

  // The caption is a message of its own under the album (T-29 with T-30's actions): the album and the caption each open
  // the menu; the caption edited shows the new words and "edited" under the album; deleted for everyone, the album
  // stays and the deleted line is a row of its own.
  testWidgets('a captioned album: the album and its caption each open the menu; edited or deleted, the album stays',
      (t) async {
    final (m, d) = await model(setUp: (d) => d.protoVersion = 9);
    final at = ms(fixedNow) - 60000;
    final items = [...d.historyMap[emily.linkId]!];
    for (var i = 0; i < 2; i++) {
      final id = hex(0xDA0 + i, 32), message = hex(0xDB0 + i);
      d.fileMap[id] = FileInfo(
          id: id,
          contact: emily.label,
          linkId: emily.linkId,
          direction: 'out',
          name: 'IMG_20$i.png',
          size: 100,
          blake3: hex(0xB3 + i),
          mime: 'image/png',
          verdict: 'clean',
          state: 'sent',
          messageId: message,
          createdMs: at + i * 1000);
      items.add(HistoryItem(
          seq: 950 + i,
          id: message,
          direction: 'out',
          kind: 'file',
          text: 'file: IMG_20$i.png (100 bytes, image/png, blake3 ${hex(0xB3 + i, 16)})',
          ts: at + i * 1000,
          localMs: at + i * 1000,
          lamport: 950 + i,
          status: 'delivered'));
    }
    final caption = hex(0xDC0);
    items.add(HistoryItem(
        seq: 952,
        id: caption,
        direction: 'out',
        kind: 'text',
        text: 'Our trip to the lake',
        ts: at + 3000,
        localMs: at + 3000,
        lamport: 952,
        status: 'delivered'));
    d.historyMap[emily.linkId] = items;
    await m.refreshFiles();
    await m.select(emily.linkId);
    await app(t, m, const Scaffold(body: ChatView(header: false)));
    await settle(t);
    expect(find.descendant(of: _key('album-caption'), matching: find.text('Our trip to the lake')), findsOneWidget);

    // The caption's own menu: an own text, so Edit and Delete are there
    await t.longPress(find.descendant(of: _key('album-caption'), matching: find.text('Our trip to the lake')));
    await t.pumpAndSettle();
    expect(_key('message-menu-lifted'), findsOneWidget);
    expect(_key('message-menu-edit'), findsOneWidget);
    expect(_key('message-menu-reply'), findsOneWidget);
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    expect(_key('message-menu-lifted'), findsNothing);

    // The album's menu
    // On its first photo (the middle of two is the gap between them)
    await t.longPressAt(t.getRect(find.byType(ChatAlbum)).centerLeft + const Offset(40, 0));
    await t.pumpAndSettle();
    expect(_key('message-menu-lifted'), findsOneWidget);
    expect(_key('message-menu-reply'), findsOneWidget);
    expect(_key('message-menu-edit'), findsNothing, reason: 'a photo has no Edit');
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();

    // Edited: the new words and "edited", still under the album
    m.onMessageChanged(MessageChanged(id: caption, linkId: emily.linkId, text: 'Our trip to the lake, day two', editedMs: 1));
    await t.pumpAndSettle();
    expect(find.descendant(of: _key('album-caption'), matching: find.text('Our trip to the lake, day two')),
        findsOneWidget);
    expect(find.descendant(of: _key('album-caption'), matching: _key('edited-$caption')), findsOneWidget);

    // Deleted for everyone: the album stays, without the caption
    await t.longPress(find.descendant(of: _key('album-caption'), matching: find.text('Our trip to the lake, day two')));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-deleteForMe'));
    await t.pumpAndSettle();
    await t.tap(_key('message-delete-everyone'));
    await t.pumpAndSettle();
    expect(find.byType(ChatAlbum), findsOneWidget, reason: 'the album stays');
    expect(_key('album-caption'), findsNothing, reason: 'no caption under it any more');
    expect(_key('deleted-$caption'), findsOneWidget, reason: 'the deleted line, a row of its own');
  });
}
