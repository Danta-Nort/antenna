// SPDX-License-Identifier: AGPL-3.0-only
// Group conversations on the phone (GROUPS.md §7, CONTROL §40), on the fake daemon:
// - the chat list shows a group next to the one-to-one chats with its last message, author and unread count, an
//   invitation with Join and Decline, and "New group"; a daemon without groups shows none of it;
// - New group: contacts with ticks, then the name, then Create; the group opens; a contact who could not be invited is
//   named with why;
// - the conversation: others' messages with their names, system lines in words, the owner's own on the right; a text
//   goes out; a left group has no composer;
// - photos and videos: many from the picker, one `group_send_file` each, as the originals by default (nothing says
//   `original: false`), the progress line, a failure with Try again; Smaller in Settings sends smaller copies;
// - the info screen: you, the admin, a member who is not a contact; the admin adds and removes; Leave;
// - "Photos and videos": empty, and a grid;
// - a photo from a member who is not a contact says it was not received (D-224); a contact's waits for its record;
//   a contact whose word that it is a member did not hold gets a system line;
// - an invitation that another contact's invitation also claimed names that contact; in a group, the claim is a line;
// - the group's name and photo (D-175): the admin renames it from the info screen and sets a photo from the phone's
//   library, placed in the circle and sent as a 512 px PNG from the staging folder; the chat list shows the photo the
//   daemon rebuilt; a member who is not the admin has neither control; the system lines in words;
// - Russian, large text (1.5× and 2×) and a group of 30 lay out without overflow; wide: the group opens beside the list.

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/host/smaller_media.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/files/file_actions.dart' show FileChooser;
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/groups/group_info.dart';
import 'package:antenna_desktop/ui/groups/group_media.dart';
import 'package:antenna_desktop/ui/groups/group_photo.dart';
import 'package:antenna_desktop/ui/groups/group_text.dart';
import 'package:antenna_desktop/ui/groups/media_many.dart';
import 'package:antenna_desktop/ui/groups/new_group.dart';
import 'package:antenna_desktop/ui/phone/media_chooser.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

final class _Platform implements PhonePlatform {
  _Platform([this.picked]);

  /// What the photo library gives (`pickMedia`).
  final String? picked;
  @override
  Future<PhonePaths> paths() async => const PhonePaths(core: '/c', links: '/l', touchId: '/t');
  @override
  Future<bool> canScanQr() async => false;
  @override
  Future<String?> scanQr({String prompt = ''}) async => null;
  @override
  Future<String?> pickMedia() async => picked;
}

/// A 900 × 600 PNG drawn here.
Future<Uint8List> _makePng() async {
  final rec = ui.PictureRecorder();
  final c = Canvas(rec);
  c.drawRect(const Rect.fromLTWH(0, 0, 900, 600), Paint()..color = Colors.teal);
  c.drawCircle(const Offset(450, 300), 120, Paint()..color = Colors.white);
  final img = await rec.endRecording().toImage(900, 600);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  return data!.buffer.asUint8List();
}

/// Wait outside FakeAsync until [done] (image decoding and encoding run in the engine).
Future<void> _until(WidgetTester t, bool Function() done) async {
  await t.runAsync(() async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await t.pump();
    }
  });
  expect(done(), isTrue);
}

final class _Picker implements MediaManyPicker {
  _Picker(this.paths);
  final List<String> paths;
  int picks = 0;
  @override
  Future<List<String>> pickMany() async {
    picks++;
    return paths;
  }
}

final class _Smaller implements SmallerMedia {
  final made = <String>[];
  @override
  Future<String> smallerCopy(String path) async {
    final out = File('${Directory.systemTemp.createTempSync('grp-small-').path}/small.jpg')..writeAsBytesSync([1, 2]);
    made.add(path);
    return out.path;
  }

  @override
  Future<void> discard(String copy) async {}
}

const _phone = Size(390, 844);
const _wide = Size(951, 669);

FakeDaemon _daemon({List<GroupInfo>? groups, Map<String, List<GroupMessage>>? lines, int proto = 8}) {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())..protoVersion = proto;
  d.groupList.addAll(groups ?? [demoFamily()]);
  d.groupLinesMap.addAll(lines ?? {demoGroupId(1): _familyLines()});
  return d;
}

/// Bob was added by Alice, a member with no link here added; Alice and the member write; one photo is there.
List<GroupMessage> _familyLines() => [
      demoLine(1, GroupLine(change: 'joined', member: demoMember(0), you: true, by: demoMember(1), byContact: 'alice'),
          minutesAgo: 60),
      demoLine(2, GroupLine(change: 'added', member: demoMember(2), by: demoMember(1), byContact: 'alice'),
          minutesAgo: 59),
      demoText(3, 'Dinner at 8?', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 30),
      demoText(4, 'Yes!', own: true, minutesAgo: 20),
      demoText(5, 'I will bring the cake', minutesAgo: 10),
    ];

Future<AppModel> _model(FakeDaemon d) async {
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow);
  await m.connect();
  return m;
}

Future<void> _app(WidgetTester t, AppModel m, {Size size = _phone, String lang = 'en', double scale = 1}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(XApp(
    model: m,
    appearance: Appearance(lang: LangChoice.values.byName(lang)),
    home: PhoneHome(platform: _Platform()),
  ));
  await t.pump(const Duration(milliseconds: 300));
}

Future<void> _openFamily(WidgetTester t) async {
  await t.tap(find.byKey(const Key('group-Family')));
  await t.pumpAndSettle();
  expect(find.byType(GroupChatPage), findsOneWidget);
}

void main() {
  tearDown(() {
    MediaManyPicker.instance = null;
    SmallerMedia.instance = null;
  });

  testWidgets('the chat list shows the group with its last message, author and unread; a new message counts', (t) async {
    final d = _daemon();
    final m = await _model(d);
    await _app(t, m);
    expect(find.byKey(const Key('group-Family')), findsOneWidget);
    expect(find.text(en.groupPreviewAuthor(en.groupSomeone, 'I will bring the cake')), findsOneWidget,
        reason: 'a member with no link here is "a group member", never a guessed name');
    expect(find.byKey(const Key('group-new')), findsOneWidget);
    expect(m.groupUnread(demoGroupId(1)), 0, reason: 'a group first seen on this device starts read');

    m.handleEvent(GroupEvent(
        groupId: demoGroupId(1),
        change: 'message',
        message: demoText(6, 'Here!', contact: 'alice', linkId: 'a1' * 16)));
    await t.pump();
    expect(m.groupUnread(demoGroupId(1)), 1);
    expect(find.text(en.groupPreviewAuthor('alice', 'Here!')), findsOneWidget);
    expect(find.text('1'), findsWidgets);

    await _openFamily(t);
    expect(m.groupUnread(demoGroupId(1)), 0, reason: 'opening the group reads it');
    await t.tap(find.byKey(const Key('group-back')));
    await t.pumpAndSettle();
    expect(m.openGroupId, isNull);
  });

  testWidgets('a daemon without groups shows no group and no New group', (t) async {
    final d = _daemon(proto: 7);
    final m = await _model(d);
    await _app(t, m);
    expect(find.byKey(const Key('group-Family')), findsNothing);
    expect(find.byKey(const Key('group-new')), findsNothing);
    expect(d.calls, isNot(contains('group_list')), reason: 'not asked before x-control/8');

    final d8 = _daemon()..groupsEnabled = false;
    final m8 = await _model(d8);
    expect(m8.groupsSupported, isFalse, reason: 'unknown_command: a daemon built before groups');
  });

  testWidgets('an invitation: Join in the row, then the wait for the admin', (t) async {
    final d = _daemon(groups: [demoFamily(status: GroupStatus.invited)], lines: {});
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    expect(find.text(ru.groupInvitedBy('alice')), findsOneWidget);
    await t.tap(find.byKey(const Key('group-accept')));
    await t.pumpAndSettle();
    expect(d.calls, contains('group_accept'));
    expect(m.groupById(demoGroupId(1))!.status, GroupStatus.joining);
    expect(find.text(ru.groupJoining), findsOneWidget);
  });

  testWidgets('an invitation another contact also claimed names that contact', (t) async {
    final d = _daemon(groups: [demoFamily(status: GroupStatus.invited, alsoInvitedBy: ['bob'])], lines: {});
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    expect(find.text(ru.groupInvitedBy('alice')), findsOneWidget);
    expect(find.text(ru.groupInviteConflict('bob')), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('in a group, another contact\'s invitation that claimed it is a line', (t) async {
    final claim = demoLine(40, GroupLine(change: 'invite_conflict', member: '00' * 32, contact: 'bob'));
    final d = _daemon(lines: {demoGroupId(1): [claim]});
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    await _openFamily(t);
    expect(find.text(ru.groupLineInviteConflict('bob')), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('New group: pick contacts, name it, create; the group opens; who was not invited is named', (t) async {
    final d = _daemon(groups: [], lines: {});
    d.inviteRefusals[jordanName] = const XControlException(XErrorCode.badRequest, 'needs an update');
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    await t.tap(find.byKey(const Key('group-new')));
    await t.pumpAndSettle();
    expect(find.byType(NewGroupPage), findsOneWidget);
    expect(find.text(ru.groupPickTitle), findsOneWidget);
    final next = find.byKey(const Key('group-next'));
    expect(t.widget<FilledButton>(find.descendant(of: next, matching: find.byType(FilledButton))).onPressed, isNull,
        reason: 'nobody picked yet');
    await t.tap(find.byKey(Key('group-pick-$emilyName')));
    await t.tap(find.byKey(Key('group-pick-$jordanName')));
    await t.pump();
    expect(find.text(ru.groupNextCount(2)), findsOneWidget);
    await t.tap(next);
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('group-name')), 'Grandma and kids');
    await t.pump();
    await t.tap(find.byKey(const Key('group-create')));
    await t.pumpAndSettle();
    expect(d.calls.where((c) => c == 'group_invite'), hasLength(2));
    expect(find.byType(GroupChatPage), findsOneWidget, reason: 'the new group opens');
    expect(find.text('Grandma and kids'), findsWidgets);
    expect(find.text(ru.groupLineCreatedYou), findsOneWidget);
    expect(find.textContaining(jordanName), findsOneWidget, reason: 'the one not invited is named');
    expect(find.textContaining(ru.groupInviteOldApp), findsOneWidget);
    expect(m.groupById(m.openGroupId!)!.sequencer, isTrue, reason: 'the creator is the admin');
  });

  testWidgets('New group offers only accepted people who are not blocked', (t) async {
    final d = FakeDaemon(contacts: [
      emily,
      jordan.copyWith(state: ContactState.request),
      ryan.copyWith(state: ContactState.requested),
      rachel.copyWith(closeness: Closeness.blocked),
    ], history: demoHistory())
      ..protoVersion = 9;
    final m = await _model(d);
    await _app(t, m);
    await t.tap(find.byKey(const Key('group-new')));
    await t.pumpAndSettle();
    expect(find.byKey(Key('group-pick-$emilyName')), findsOneWidget);
    for (final who in [jordanName, ryan.label, rachel.label]) {
      expect(find.byKey(Key('group-pick-$who')), findsNothing, reason: '$who: a request, not accepted yet, or blocked');
    }
  });

  testWidgets('the conversation: names over others\' bubbles, system lines in Russian, a text goes out', (t) async {
    final d = _daemon();
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    await _openFamily(t);
    expect(find.text(ru.groupLineAddedYou('alice')), findsOneWidget);
    expect(find.text(ru.groupLineAdded('alice', ru.groupSomeone)), findsOneWidget);
    expect(find.text('alice'), findsWidgets, reason: "the author's name over her bubble");
    expect(find.text('Dinner at 8?'), findsOneWidget);
    expect(find.text(ru.groupMembersCount(3)), findsOneWidget);

    await t.enterText(find.byKey(const Key('group-input')), 'Hello everyone');
    await t.pump();
    await t.tap(find.byKey(const Key('group-send')));
    await t.pumpAndSettle();
    expect(d.calls, contains('group_send'));
    expect(find.text('Hello everyone'), findsOneWidget);
    final input = t.widget<TextField>(find.byKey(const Key('group-input')));
    expect(input.controller!.text, isEmpty);
  });

  testWidgets('photos and videos: many at once, the originals by default, the progress, a failure with Try again',
      (t) async {
    final d = _daemon();
    final dir = Directory.systemTemp.createTempSync('grp-pick-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final paths = [
      for (final n in ['IMG_0001.heic', 'IMG_0002.mov', 'IMG_0003.heic'])
        (File('${dir.path}/$n')..writeAsBytesSync([0, 1, 2, 3])).path,
    ];
    MediaManyPicker.instance = _Picker(paths);
    d.groupFileFailures.add(const XControlException(XErrorCode.network, 'offline'));
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    await _openFamily(t);

    // On a computer too the picked files wait in the send review for its Send (class B: they went at once)
    await t.tap(find.byKey(const Key('group-attach')));
    await t.pumpAndSettle();
    expect(d.groupFileSends, isEmpty, reason: 'nothing goes before Send');
    await t.tap(find.byKey(const Key('review-send')));
    await t.pump();
    expect(find.byKey(const Key('group-send-progress')), findsOneWidget);
    await t.pumpAndSettle();
    expect(d.groupFileSends.map((r) => r.path), paths, reason: 'one group_send_file per pick, in the picked order');
    for (final r in d.groupFileSends) {
      expect(r.original, isTrue);
      expect(r.fields.containsKey('original'), isFalse, reason: 'the original is the default: nothing says otherwise');
    }
    expect(find.text(ru.groupSendFailed(1)), findsOneWidget);
    expect(d.groupLinesMap[demoGroupId(1)]!.where((x) => x.kind == 'file'), hasLength(2));

    await t.tap(find.byKey(const Key('group-send-retry')));
    await t.pumpAndSettle();
    expect(d.groupFileSends, hasLength(4));
    expect(d.groupFileSends.last.path, paths.first, reason: 'the one that failed goes again');
    expect(find.byKey(const Key('group-send-progress')), findsNothing, reason: 'all went: the line goes');
    expect(d.groupLinesMap[demoGroupId(1)]!.where((x) => x.kind == 'file'), hasLength(3));
  });

  testWidgets('Smaller in Settings: a smaller copy goes, marked as not the original', (t) async {
    final d = _daemon();
    final dir = Directory.systemTemp.createTempSync('grp-pick-');
    addTearDown(() => dir.deleteSync(recursive: true));
    // A HEIC's `ftyp` box: the classifier types a photo by its bytes
    final photo = File('${dir.path}/IMG_0009.heic')..writeAsBytesSync([...[0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63, 0, 0, 0, 0, 0x6D, 0x69, 0x66, 0x31, 0x68, 0x65, 0x69, 0x63], ...List.filled(4096, 7)]);
    final smaller = _Smaller();
    SmallerMedia.instance = smaller;
    MediaManyPicker.instance = _Picker([photo.path]);
    final m = await _model(d);
    m.mediaOriginalDefault = false;
    await _app(t, m);
    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-attach')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('review-send')));
    // An own file on its way may show a spinner: frames, not settling
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(smaller.made, [photo.path]);
    expect(d.groupFileSends.single.original, isFalse);
    expect(d.groupFileSends.single.fields['original'], false);
    expect(d.groupFileSends.single.path, isNot(photo.path));
  });

  testWidgets('info: you, the creator, a member who is not a contact; the creator removes; Leave', (t) async {
    final d = _daemon(groups: [demoFamily(admin: true)]);
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-header')));
    await t.pumpAndSettle();
    expect(find.byType(GroupInfoPage), findsOneWidget);
    expect(find.text(ru.groupYou), findsOneWidget);
    expect(find.text(ru.groupCreator), findsOneWidget);
    expect(find.text(ru.groupNotContact), findsOneWidget);
    expect(find.byKey(const Key('group-add-members')), findsOneWidget);

    // A member's actions open from the member (D-197)
    await t.tap(find.byKey(Key('group-member-${demoMember(1).substring(0, 8)}')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(Key('group-remove-${demoMember(1).substring(0, 8)}')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('group-confirm')));
    await t.pumpAndSettle();
    expect(d.calls, contains('group_remove'));
    expect(m.groupById(demoGroupId(1))!.members, hasLength(2));
    expect(m.linesOf(demoGroupId(1)).last.line?.change, 'removed');

    await t.scrollUntilVisible(find.byKey(const Key('group-leave')), 200);
    await t.tap(find.byKey(const Key('group-leave')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('group-confirm')));
    await t.pumpAndSettle();
    expect(m.groupById(demoGroupId(1))!.hasLeft, isTrue);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('group-state-bar')), findsOneWidget, reason: 'a left group has no composer');
    expect(find.byKey(const Key('group-input')), findsNothing);
    expect(find.text(ru.groupLineLeftYou), findsOneWidget);
  });

  testWidgets('a member who is not an admin sees who adds, and no member actions', (t) async {
    final m = await _model(_daemon());
    await _app(t, m);
    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-header')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('group-add-members')), findsNothing);
    expect(find.byIcon(Icons.person_remove_outlined), findsNothing);
    expect(find.text(en.groupOnlyCreatorAdds('alice')), findsOneWidget);
    await t.tap(find.byKey(Key('group-member-${demoMember(2).substring(0, 8)}')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('group-member-make-admin')), findsNothing);
  });

  testWidgets('the admin renames the group from its info; the line says who; a bad name is said in words', (t) async {
    final d = _daemon(groups: [demoFamily(admin: true)]);
    final m = await _model(d);
    await _app(t, m);
    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-header')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('group-info-rename')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('group-name-field')), 'The Smiths');
    await t.tap(find.byKey(const Key('group-name-save')));
    await t.pumpAndSettle();
    expect(d.calls, contains('group_rename'));
    expect(m.groupById(demoGroupId(1))!.name, 'The Smiths');
    expect(find.text('The Smiths'), findsOneWidget);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(find.text(en.groupLineRenamedYou('The Smiths')), findsOneWidget);
    expect(groupLineText(ru, const GroupLine(change: 'renamed', member: 'm', contact: 'alice', name: 'Family')),
        ru.groupLineRenamed('alice', 'Family'));
    expect(groupLineText(en, const GroupLine(change: 'photo', member: 'm', contact: 'alice')), en.groupLinePhoto('alice'));
    expect(groupLineText(en, const GroupLine(change: 'photo_removed', member: 'm', you: true)),
        en.groupLinePhotoRemovedYou);
  });

  testWidgets('the admin sets a photo from the library: placed in the circle, a 512 px PNG from the staging folder; '
      'the chat list shows the daemon\'s photo; Remove photo goes back to initials', (t) async {
    final tmp = Directory.systemTemp.createTempSync('group_photo_test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final staging = OutgoingStaging.instance;
    OutgoingStaging.instance = OutgoingStaging('${tmp.path}/outgoing');
    addTearDown(() => OutgoingStaging.instance = staging);
    final src = File('${tmp.path}/IMG_0042.png');
    await t.runAsync(() async => src.writeAsBytesSync(await _makePng()));
    final old = FileChooser.instance;
    FileChooser.instance = PhoneMediaChooser(_Platform(src.path));
    addTearDown(() => FileChooser.instance = old);

    final d = _daemon(groups: [demoFamily(admin: true)]);
    final m = await _model(d);
    await _app(t, m);
    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-header')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('group-info-photo')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('group-photo-remove')), findsNothing, reason: 'no photo yet');
    await t.runAsync(() async => t.tap(find.byKey(const Key('group-photo-choose'))));
    await _until(t, () => find.byType(GroupPhotoPage).evaluate().isNotEmpty);
    expect(find.text(en.groupPhotoHint), findsOneWidget);
    await t.runAsync(() async => t.tap(find.byKey(const Key('group-photo-use'))));
    await _until(t, () => d.groupPhotoCalls.isNotEmpty && find.byType(GroupPhotoPage).evaluate().isEmpty);
    final sent = d.groupPhotoCalls.single;
    expect(sent.path, isNot(src.path), reason: 'never the original file');
    expect(OutgoingStaging.instance!.owns(sent.path!), isTrue);
    expect(File(sent.path!).existsSync(), isFalse, reason: 'deleted once the daemon answered');
    final id = m.groupById(demoGroupId(1))!.photo!;
    await _until(t, () => d.picturePhotoCalls.contains(id));
    await t.pump();
    // The chat's header and then the list's row draw the daemon's rebuilt photo
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(find.descendant(of: find.byKey(const Key('group-header')), matching: find.byType(Image)), findsOneWidget);
    await t.tap(find.byKey(const Key('group-back')));
    await t.pumpAndSettle();
    final row = find.byKey(const Key('group-Family'));
    expect(find.descendant(of: row, matching: find.byType(Image)), findsOneWidget);

    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-header')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('group-info-photo')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('group-photo-remove')));
    await t.pumpAndSettle();
    expect(d.groupPhotoCalls.last.remove, isTrue);
    expect(m.groupById(demoGroupId(1))!.photo, isNull);
  });

  testWidgets('a member who is not the admin can neither rename the group nor change its photo', (t) async {
    final m = await _model(_daemon());
    await _app(t, m);
    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-header')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('group-info-rename')), findsNothing);
    expect(find.byKey(const Key('group-info-photo')), findsNothing);
  });

  testWidgets(
      'a photo from a member who is not a contact says it was not received; a contact\'s waits for its record; '
      'a contact who could not be confirmed is said in a line',
      (t) async {
    final stranger = demoFileMessage(30, 'f8${'1'.padLeft(30, '0')}', minutesAgo: 2);
    final fromAlice = demoFileMessage(31, 'f8${'2'.padLeft(30, '0')}', contact: 'alice', linkId: 'a1' * 16, minutesAgo: 1);
    expect(stranger.fileNotReceived, isTrue);
    expect(fromAlice.fileNotReceived, isFalse);
    final mismatch = demoLine(32, GroupLine(change: 'contact_mismatch', member: demoMember(3), contact: 'bob'));
    final d = _daemon(lines: {demoGroupId(1): [stranger, fromAlice, mismatch]});
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    await _openFamily(t);
    // The demo's message IDs share their first 8 characters, so each key matches by kind, not by message
    final prefix = stranger.id.substring(0, 8);
    expect(find.byKey(Key('group-file-not-received-$prefix')), findsOneWidget, reason: "only the stranger's file");
    expect(find.text(ru.groupFileNotReceived), findsOneWidget);
    expect(find.byKey(Key('group-file-wait-$prefix')), findsOneWidget,
        reason: "only the contact's photo waits for its record; nothing waits for a file that never comes");
    // A contact whose word that it is a member did not hold (D-224): said in words, once
    expect(find.text(ru.groupLineContactMismatch('bob')), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('Photos and videos: empty, then the group\'s photos as a grid', (t) async {
    final d = _daemon(lines: {demoGroupId(1): []});
    final m = await _model(d);
    await _app(t, m, lang: 'ru');
    await _openFamily(t);
    await t.tap(find.byKey(const Key('group-media')));
    await t.pumpAndSettle();
    expect(find.byType(GroupMediaPage), findsOneWidget);
    expect(find.text(ru.groupMediaEmpty), findsOneWidget);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();

    for (var i = 0; i < 4; i++) {
      final id = 'f9${'$i'.padLeft(30, '0')}';
      d.fileMap[id] = FileInfo(
        id: id,
        contact: 'alice',
        linkId: 'a1' * 16,
        direction: 'in',
        name: 'IMG_000$i.png',
        size: 100,
        blake3: '00' * 32,
        state: 'offered',
        createdMs: groupNow,
        senderMime: 'image/png',
      );
      d.groupLinesMap[demoGroupId(1)]!.add(demoFileMessage(20 + i, id, name: 'IMG_000$i.png', mime: 'image/png'));
    }
    await m.refreshFiles();
    await m.loadGroupMessages(demoGroupId(1));
    await t.pump();
    expect(m.groupMedia(demoGroupId(1)), hasLength(4));
    await t.tap(find.byKey(const Key('group-media')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('group-media-grid')), findsOneWidget);
  });

  for (final scale in [1.5, 2.0]) {
    testWidgets('large text ×$scale in Russian: the list, the conversation, the info and New group fit', (t) async {
      final many = [
        GroupMember(memberId: demoMember(0), you: true, sequencer: true),
        for (var i = 1; i < 30; i++) GroupMember(memberId: demoMember(i), contact: 'Cousin number $i', linkId: '$i' * 32),
      ];
      final d = _daemon(groups: [
        GroupInfo(groupId: demoGroupId(1), name: 'Family', status: GroupStatus.member, sequencer: true, members: many),
        demoFamily(status: GroupStatus.invited, id: 2, name: 'Grandmother, grandchildren and all the cousins'),
      ]);
      final m = await _model(d);
      await _app(t, m, lang: 'ru', scale: scale);
      expect(t.takeException(), isNull);
      await _openFamily(t);
      expect(t.takeException(), isNull);
      expect(find.text(ru.groupMembersCount(30)), findsOneWidget);
      await t.tap(find.byKey(const Key('group-header')));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      await t.scrollUntilVisible(find.byKey(const Key('group-leave')), 300);
      expect(t.takeException(), isNull);
      await t.tap(find.byType(BackButton));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('group-back')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('group-new')));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('wide: the group opens next to the list; a contact tapped takes its place', (t) async {
    final m = await _model(_daemon());
    await _app(t, m, size: _wide);
    await t.tap(find.byKey(const Key('group-Family')));
    await t.pumpAndSettle();
    expect(find.byType(GroupChatPage), findsNothing);
    expect(find.byType(GroupChatView), findsOneWidget);
    await t.tap(find.byKey(Key('contact-$emilyName')));
    await t.pumpAndSettle();
    expect(find.byType(GroupChatView), findsNothing);
    expect(m.openGroupId, isNull);
  });
}
