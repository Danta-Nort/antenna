// SPDX-License-Identifier: AGPL-3.0-only
// Note to Self (D-196), as Signal's Note to Self and Telegram's Saved Messages, on the fake daemon:
// - the row is first in Chats, above Antenna Support, with the owner's picture and the note badge, and pinned;
// - it opens an ordinary chat screen: the composer with photos, a file and the field, no call buttons;
// - a text and a photo sent show as notes on the right with the "saved" mark ("sent to your other devices" when the
//   owner has some), the header says where notes go;
// - the header's search keeps only the notes with the words;
// - a daemon without notes shows no row;
// - a note has every chat's actions from the one table (T-30): the long-press menu, a swipe to reply with the quote
//   bar, Select with its bars, Edit and Delete, through the daemon (`note_edit`, `note_add.reply_to`, `note_delete`),
//   so they reach every own device (D-216);
// - an edit, a quote and a deletion made on another own device show here, from the `note` event (D-216);
// - the edits and quotes an older window kept in notes_local.json move to the daemon once, and the file goes.

import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/host/phone_platform.dart';
import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/appearance.dart';
import 'package:antenna_desktop/state/notes.dart' show NoteLocal, NotesLocalStore;
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/groups/media_many.dart';
import 'package:antenna_desktop/ui/phone/phone_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_notes.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');
final ru = l10nFor('ru');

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

final class _Picker implements MediaManyPicker {
  _Picker(this.paths);
  final List<String> paths;
  @override
  Future<List<String>> pickMany() async => paths;
}

Future<(AppModel, FakeDaemon)> _phone({bool notes = true, int devices = 0, List<String> seed = const []}) async {
  final d = FakeDaemon(contacts: demoContacts(), history: demoHistory())
    ..protoVersion = 9
    ..supportBuilt = true
    ..notesEnabled = notes
    ..noteDeviceCount = devices;
  for (var i = 0; i < seed.length; i++) {
    d.noteList.add(demoNote(i + 1, seed[i], minutesAgo: 60 - i));
  }
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
  await m.connect();
  return (m, d);
}

Future<void> _app(WidgetTester t, AppModel m, {LangChoice? lang}) async {
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(
      model: m, appearance: lang == null ? null : Appearance(lang: lang), home: PhoneHome(platform: _Platform())));
  for (var i = 0; i < 6; i++) {
    await t.pump(const Duration(milliseconds: 200));
  }
}

Finder _key(String k) => find.byKey(Key(k));

/// A finger drags [by] slowly, in ten moves, then lets go.
Future<void> _drag(WidgetTester t, Finder f, Offset by) async {
  final g = await t.startGesture(t.getCenter(f));
  for (var i = 0; i < 10; i++) {
    await g.moveBy(by / 10);
    await t.pump(const Duration(milliseconds: 16));
  }
  await g.up();
  await t.pumpAndSettle();
}

Future<void> _openNotes(WidgetTester t) async {
  await t.tap(_key('notes-row'));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('Note to Self is first in Chats, above Support, with the badge and the pin', (t) async {
    final (m, _) = await _phone(seed: ['Passport is in the blue folder']);
    await _app(t, m);
    expect(_key('notes-row'), findsOneWidget);
    expect(find.descendant(of: _key('notes-row'), matching: _key('notes-badge')), findsOneWidget);
    expect(find.descendant(of: _key('notes-row'), matching: _key('notes-pinned')), findsOneWidget);
    expect(find.descendant(of: _key('notes-row'), matching: find.text(en.notesTitle)), findsOneWidget);
    expect(find.descendant(of: _key('notes-row'), matching: find.text('Passport is in the blue folder')), findsOneWidget);
    final support = find.byKey(const Key('contact-Antenna Support'));
    expect(support, findsOneWidget);
    expect(t.getTopLeft(_key('notes-row')).dy, lessThan(t.getTopLeft(support).dy));
    // Every other row is below it too
    for (final c in demoContacts()) {
      final row = find.byKey(Key('contact-${c.label}'));
      if (row.evaluate().isEmpty) continue;
      expect(t.getTopLeft(_key('notes-row')).dy, lessThan(t.getTopLeft(row).dy), reason: c.label);
    }
  });

  testWidgets('Russian: the word for "Notes"', (t) async {
    final (m, _) = await _phone();
    await _app(t, m, lang: LangChoice.ru);
    // The maintainer's name for it in Russian
    expect(ru.notesTitle, '\u0417\u0430\u043c\u0435\u0442\u043a\u0438');
    expect(find.descendant(of: _key('notes-row'), matching: find.text(ru.notesTitle)), findsOneWidget);
  });

  testWidgets('opening shows a chat screen: photos, a file, the field; no calls; where notes go', (t) async {
    final (m, _) = await _phone();
    await _app(t, m);
    await _openNotes(t);
    expect(_key('notes-view'), findsOneWidget);
    expect(_key('notes-back'), findsOneWidget);
    expect(_key('notes-input'), findsOneWidget);
    expect(_key('notes-photos'), findsOneWidget);
    expect(_key('notes-attach'), findsOneWidget);
    expect(_key('notes-search-toggle'), findsOneWidget);
    expect(_key('notes-empty'), findsOneWidget);
    expect(t.widget<Text>(_key('notes-devices')).data, en.notesThisDeviceOnly);
    // No call buttons in this chat
    expect(find.byIcon(Icons.call_outlined), findsNothing);
    expect(find.byIcon(Icons.videocam_outlined), findsNothing);
    expect(m.notesOpen, isTrue);
    await t.tap(_key('notes-back'));
    await t.pumpAndSettle();
    expect(m.notesOpen, isFalse);
  });

  testWidgets('a text and a photo sent show on the right with their mark', (t) async {
    final (m, d) = await _phone(devices: 1);
    await _app(t, m);
    await _openNotes(t);
    expect(t.widget<Text>(_key('notes-devices')).data, en.notesDevices(1));
    await t.enterText(_key('notes-input'), 'Buy milk');
    await t.pump();
    await t.tap(_key('notes-send'));
    await t.pumpAndSettle();
    expect(d.noteList.single.text, 'Buy milk');
    final id = d.noteList.single.id;
    expect(find.descendant(of: _key('note-$id'), matching: find.text('Buy milk')), findsOneWidget);
    expect(_key('note-synced-$id'), findsOneWidget);
    // On the right half of the screen
    expect(t.getTopRight(find.text('Buy milk')).dx, greaterThan(390 / 2));
    expect(find.descendant(of: _key('notes-row-preview'), matching: find.text('Buy milk')), findsNothing,
        reason: 'the list is behind the page');

    final dir = Directory.systemTemp.createTempSync('notes-test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final png = File('${dir.path}/IMG_0001.png')..writeAsBytesSync(onePixelPng);
    MediaManyPicker.instance = _Picker([png.path]);
    addTearDown(() => MediaManyPicker.instance = null);
    await t.tap(_key('notes-photos'));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pumpAndSettle();
    // The phone's send review first (T-29), then its Send
    expect(d.noteFileSends, isEmpty);
    await t.tap(_key('review-send'));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await t.pumpAndSettle();
    expect(d.noteFileSends.single.path, png.path);
    final photo = d.noteList.last.id;
    expect(_key('note-photo-$photo'), findsOneWidget);
    expect(_key('note-synced-$photo'), findsOneWidget);
  });

  testWidgets('a note on this device only carries the "saved" mark; one from another device says where from', (t) async {
    final (m, d) = await _phone();
    d.noteList.add(demoNote(7, 'From the laptop', minutesAgo: 3, from: 'MacBook'));
    await _app(t, m);
    await _openNotes(t);
    await t.enterText(_key('notes-input'), 'Here only');
    await t.pump();
    await t.tap(_key('notes-send'));
    await t.pumpAndSettle();
    final here = d.noteList.last.id;
    expect(_key('note-saved-$here'), findsOneWidget);
    expect(find.text(en.notesFrom('MacBook')), findsOneWidget);
  });

  testWidgets('the search keeps only the notes with the words', (t) async {
    final (m, _) = await _phone(seed: ['Buy milk', 'Call Anna', 'https://example.com/recipe']);
    await _app(t, m);
    await _openNotes(t);
    expect(find.text('Buy milk'), findsOneWidget);
    expect(find.text('Call Anna'), findsOneWidget);
    await t.tap(_key('notes-search-toggle'));
    await t.pumpAndSettle();
    await t.enterText(_key('notes-search'), 'anna');
    await t.pumpAndSettle();
    expect(find.text('Call Anna'), findsOneWidget);
    expect(find.text('Buy milk'), findsNothing);
    expect(find.text('https://example.com/recipe'), findsNothing);
    await t.enterText(_key('notes-search'), 'nothing like it');
    await t.pumpAndSettle();
    expect(find.text(en.notesNothingFound), findsOneWidget);
    // Closing the search shows every note again
    await t.tap(_key('notes-search-toggle'));
    await t.pumpAndSettle();
    expect(find.text('Buy milk'), findsOneWidget);
    expect(find.text('Call Anna'), findsOneWidget);
  });

  testWidgets("a note's actions are every chat's: menu, swipe to reply, edit, select, delete", (t) async {
    final (m, d) = await _phone(seed: ['Buy milk', 'Call Anna']);
    await _app(t, m);
    await _openNotes(t);
    final milk = d.noteList[0].id, anna = d.noteList[1].id;
    Finder words(String id, String text) => find.descendant(of: _key('note-$id'), matching: find.text(text));

    // The long press opens the table's menu: no reactions, no Delete for everyone, no Info
    await t.longPress(words(milk, 'Buy milk'));
    await t.pumpAndSettle();
    for (final a in ['reply', 'copy', 'forward', 'select', 'selectText', 'edit', 'deleteForMe']) {
      expect(_key('message-menu-$a'), findsOneWidget, reason: a);
    }
    expect(_key('reaction-bar'), findsNothing);
    expect(_key('message-menu-info'), findsNothing);

    // Edit: the words go into the field, Send replaces them on every own device (the daemon's `note_edit`)
    await t.tap(_key('message-menu-edit'));
    await t.pumpAndSettle();
    expect(_key('composer-edit-bar'), findsOneWidget);
    expect(t.widget<TextField>(_key('notes-input')).controller!.text, 'Buy milk');
    await t.enterText(_key('notes-input'), 'Buy oat milk');
    await t.pump();
    await t.tap(_key('notes-send'));
    await t.pumpAndSettle();
    expect(words(milk, 'Buy oat milk'), findsOneWidget);
    expect(_key('edited-$milk'), findsOneWidget);
    expect(d.noteList.length, 2, reason: 'an edit adds no note');
    expect((d.noteEdits.single.id, d.noteEdits.single.text), (milk, 'Buy oat milk'));
    expect(d.noteList[0].text, 'Buy oat milk', reason: 'the daemon has the edit, so every own device gets it');

    // A swipe to the right answers: the quote bar, then the new note carries the quote
    await _drag(t, words(anna, 'Call Anna'), const Offset(120, 0));
    expect(_key('composer-quote-bar'), findsOneWidget);
    await t.enterText(_key('notes-input'), 'Tomorrow');
    await t.pump();
    await t.tap(_key('notes-send'));
    await t.pumpAndSettle();
    expect(_key('composer-quote-bar'), findsNothing);
    final answer = d.noteList.last.id;
    expect(d.noteList.last.text, 'Tomorrow');
    expect(m.noteReply(answer)?.id, anna);
    expect(d.noteList.last.reply?.id, anna, reason: 'the quote went with note_add, so every own device has it');
    expect(words(answer, 'Call Anna'), findsOneWidget, reason: 'the quote in the bubble');

    // Select: the circles and both bars; Delete goes from every own device (Note to Self has no "for everyone")
    await t.longPress(words(anna, 'Call Anna'));
    await t.pumpAndSettle();
    await t.tap(_key('message-menu-select'));
    await t.pumpAndSettle();
    expect(_key('selection-header'), findsOneWidget);
    expect(_key('selection-bar'), findsOneWidget);
    expect(_key('notes-input'), findsNothing);
    await t.tap(_key('selection-delete'));
    await t.pumpAndSettle();
    expect(_key('message-delete-everyone'), findsNothing);
    await t.tap(_key('message-delete-me'));
    await t.pumpAndSettle();
    expect(d.noteList.any((n) => n.id == anna), isFalse);
    expect(_key('selection-bar'), findsNothing);
    // The quote of a note that is gone keeps no words of it
    expect(m.noteReply(answer)?.found, isFalse);
  });

  testWidgets("another own device's edit, quote and deletion show here (D-216)", (t) async {
    final (m, d) = await _phone(seed: ['Buy milk', 'Call Anna', 'Passport in the blue folder']);
    await _app(t, m);
    await _openNotes(t);
    final milk = d.noteList[0].id, anna = d.noteList[1].id, passport = d.noteList[2].id;
    Finder words(String id, String text) => find.descendant(of: _key('note-$id'), matching: find.text(text));

    // The laptop edits a note: the words change here and it says "edited"
    m.onNoteEvent(d.changeFromOtherDevice(milk, text: 'Buy oat milk'));
    await t.pumpAndSettle();
    expect(words(milk, 'Buy oat milk'), findsOneWidget);
    expect(_key('edited-$milk'), findsOneWidget);
    // The laptop's note answers another: the quote shows in its bubble
    m.onNoteEvent(d.changeFromOtherDevice(passport, replyTo: anna));
    await t.pumpAndSettle();
    expect(m.noteReply(passport)?.id, anna);
    expect(words(passport, 'Call Anna'), findsOneWidget, reason: 'the quote in the bubble');
    // The laptop deletes a note: it goes here too, and the quote of it keeps none of its words
    m.onNoteEvent(d.changeFromOtherDevice(anna, deleted: true));
    await t.pumpAndSettle();
    expect(_key('note-$anna'), findsNothing);
    expect(m.noteReply(passport)?.found, isFalse);
    expect(d.noteEdits, isEmpty, reason: 'nothing was sent back');
  });

  testWidgets('a quote on an older daemon: the note still goes, without it', (t) async {
    final (m, d) = await _phone(seed: ['Call Anna']);
    d.noteChanges = false;
    await _app(t, m);
    await _openNotes(t);
    final anna = d.noteList[0].id;
    await _drag(t, find.descendant(of: _key('note-$anna'), matching: find.text('Call Anna')), const Offset(120, 0));
    await t.enterText(_key('notes-input'), 'Tomorrow');
    await t.pump();
    await t.tap(_key('notes-send'));
    await t.pumpAndSettle();
    expect(d.noteList.last.text, 'Tomorrow');
    expect(d.noteList.last.reply, isNull);
  });

  test('the edits and quotes kept in notes_local.json move to the daemon once, then the file goes', () async {
    final dir = Directory.systemTemp.createTempSync('notes_local');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/notes_local.json');
    final (m, d) = await _phone(seed: ['Buy milk', 'Call Anna', 'Tomorrow']);
    final milk = d.noteList[0].id, anna = d.noteList[1].id, tomorrow = d.noteList[2].id;
    file.writeAsStringSync(jsonEncode({
      milk: const NoteLocal(text: 'Buy oat milk', editedMs: 1).toJson(),
      tomorrow: NoteLocal(replyTo: anna, replySnippet: 'Call Anna').toJson(),
      _hexId(99): const NoteLocal(text: 'a note no longer here').toJson(),
    }));
    m
      ..notesLocalStore = NotesLocalStore(file.path)
      ..clearNotes();
    await m.refreshNotes();
    await pumpEventQueue();
    expect([for (final e in d.noteEdits) (e.id, e.text, e.replyTo)],
        unorderedEquals([(milk, 'Buy oat milk', null), (tomorrow, null, anna)]));
    expect(d.noteList[0].text, 'Buy oat milk');
    expect(d.noteList[2].reply?.id, anna);
    expect(file.existsSync(), isFalse, reason: 'nothing writes it any more');
    // Once: a second read sends nothing
    await m.refreshNotes();
    await pumpEventQueue();
    expect(d.noteEdits.length, 2);
    expect(m.noteText(m.notes.first), 'Buy oat milk');
  });

  testWidgets('a daemon without notes shows no row', (t) async {
    final (m, _) = await _phone(notes: false);
    await _app(t, m);
    expect(_key('notes-row'), findsNothing);
    expect(m.notesSupported, isFalse);
  });
}

String _hexId(int n) => n.toRadixString(16).padLeft(32, '0');

/// A 1×1 PNG.
const onePixelPng = <int>[
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, //
  0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, //
  0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0, 0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, //
  0x1d, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82, //
];
