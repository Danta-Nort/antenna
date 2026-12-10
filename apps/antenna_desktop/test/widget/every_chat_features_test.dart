// SPDX-License-Identifier: AGPL-3.0-only
// One action, one path, in every chat (class B of docs/CHECKLIST.md "Where the person meets it": T-7, T-12, T-20,
// T-21, T-22). A feature that works in one kind of chat and not in another is the class: an @name could be tapped in a
// chat with a person and not in a group (T-12), a reaction showed under a text and not under photos (T-20), a
// screenshot waited in one composer and went at once from another (T-21), several photos were one album in one chat
// and single files in another (T-22). The table runs each feature the same way, with real pointer events, in a chat
// with a person, Support, an agent's chat, a group and Note to Self, on a phone (390 x 844) and a computer, wherever
// the feature applies:
//
// - mention: a tap on the @name of a message opens that person's chat;
// - link: a web address in a message is the same plain words in every chat (SPEC §9: a contact's text has no links);
// - reaction: the menu's bar puts one and it shows under the message (the chats with a contact: groups and Note to
//   Self have no reactions in the core yet, CONTROL §47, and offer no bar);
// - edit and delete: the menu's Edit puts the words in the field, Send changes the message; Delete takes it away;
// - reply: the menu's Reply quotes the message, and the answer shows the quote;
// - photos: three photos pasted into the chat's field go as one Send, in order, with the words typed with them: on a
//   phone through the send review, on a computer from the composer, where they wait until Send;
// - photo and voice: on a phone the review's microphone sends the photos and then the voice message (every chat that
//   records voice messages: groups have none yet, D-213; a computer records none in any chat).

import 'dart:async';
import 'dart:io';

import 'package:antenna_desktop/host/outgoing_staging.dart';
import 'package:antenna_desktop/host/voice_notes.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/state/support_contact.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/chat/bubble_text.dart';
import 'package:antenna_desktop/ui/chat/chat_view.dart';
import 'package:antenna_desktop/ui/chat/composer.dart';
import 'package:antenna_desktop/ui/chat/message_marks.dart' show QuoteInBubble;
import 'package:antenna_desktop/ui/chat/paste_files.dart';
import 'package:antenna_desktop/ui/groups/group_chat.dart';
import 'package:antenna_desktop/ui/notes/notes_chat.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/fake_groups.dart';
import '../support/fake_notes.dart';
import '../support/fake_voice.dart';
import '../support/fixtures.dart';
import '../support/png.dart';

enum _Chat { person, support, agent, group, notes }

enum _Layout { phone, computer }

enum _Feature { mention, link, reaction, edit, delete, reply, photos, photoAndVoice }

/// Where a feature applies, and why not elsewhere.
bool _applies(_Feature f, _Chat c, _Layout l) => switch (f) {
      // The core keeps reactions for a contact's messages only (CONTROL §47)
      _Feature.reaction => c != _Chat.group && c != _Chat.notes,
      // Voice messages are recorded on a phone, and a group's files carry no waveform yet (D-213)
      _Feature.photoAndVoice => l == _Layout.phone && c != _Chat.group,
      _ => true,
    };

final _mia = contact('Mia Chen', 71, trust: 4, created: ago(days: 2));
final _support = contact(supportLabel, 73, trust: 2, username: supportUsername, created: ago(days: 2));
final _agent = contact('Build helper', 79, trust: 3, peerKind: 'agent', created: ago(days: 2));
final _leo = contact('Leo Park', 60, trust: 3, username: 'leo_park', created: ago(days: 2));

/// The other side's words (Note to Self: an earlier note of mine), with an @name and a web address.
const _words = 'Ask @leo_park about https://example.com/menu tonight';
const _url = 'https://example.com/menu';
const _alice = 'a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1';

Finder _key(String k) => find.byKey(Key(k));

/// One chat of the table: the model, the fake, which message is the other side's words and which is my "Ok".
final class _Case {
  _Case(this.chat, this.layout, this.m, this.d, {required this.words, required this.mine});
  final _Chat chat;
  final _Layout layout;
  final AppModel m;
  final FakeDaemon d;
  final String words;
  final String mine;

  bool get phone => layout == _Layout.phone;

  String get field => switch (chat) { _Chat.group => 'group-input', _Chat.notes => 'notes-input', _ => 'composer' };

  String get send => switch (chat) { _Chat.group => 'group-send', _Chat.notes => 'notes-send', _ => 'send' };

  ContactInfo? get contact => switch (chat) {
        _Chat.person => _mia,
        _Chat.support => _support,
        _Chat.agent => _agent,
        _ => null,
      };

  /// The names of the files this chat's Send gave the daemon, in order.
  List<String> get sentFiles => switch (chat) {
        _Chat.group => [for (final r in d.groupFileSends) r.path.split('/').last],
        _Chat.notes => [for (final r in d.noteFileSends) r.path.split('/').last],
        _ => [for (final p in d.shared) p.split('/').last],
      };

  /// The texts this chat's Send gave the daemon, in order.
  List<String> get sentTexts => switch (chat) {
        _Chat.group => [for (final r in d.groupSends) r.text],
        _Chat.notes => [for (final n in d.noteList.skip(2)) if (n.kind == 'text') n.text ?? ''],
        _ => [
            for (final h in d.historyMap[contact!.linkId]!.skip(2))
              if (h.kind == 'text' && h.outgoing) h.text,
          ],
      };
}

/// Real work (copies, the daemon's replies) outside the fake clock, then a few frames.
Future<void> _settle(WidgetTester t, [int ms = 300]) async {
  for (var i = 0; i < 8; i++) {
    await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms ~/ 8)));
    await t.pump(const Duration(milliseconds: 50));
  }
}

/// Frames and real time until [done] holds, or about six seconds of real time: a Send copies files and waits for the
/// daemon's replies one by one.
Future<void> _until(WidgetTester t, bool Function() done) async {
  for (var i = 0; i < 40 && !done(); i++) {
    await _settle(t, 150);
  }
  await t.pumpAndSettle();
}

Future<_Case> _open(WidgetTester t, _Chat chat, _Layout layout) async {
  final d = FakeDaemon(contacts: [_mia, _support, _agent, _leo], history: {})
    ..protoVersion = 9
    ..supportBuilt = true
    ..notesEnabled = true
    ..shareAsNode = true;
  late final String words, mine;
  late final Widget view;
  late final Future<void> Function(AppModel m) open;
  switch (chat) {
    case _Chat.person || _Chat.support || _Chat.agent:
      final c = switch (chat) { _Chat.person => _mia, _Chat.support => _support, _ => _agent };
      final a = msg(901, false, _words, ago(minutes: 6));
      final b = msg(902, true, 'Ok', ago(minutes: 5));
      d.historyMap[c.linkId] = [a, b];
      (words, mine) = (a.id, b.id);
      view = const ChatView(header: false);
      open = (m) => m.select(c.linkId);
    case _Chat.group:
      final a = demoText(1, _words, contact: 'alice', linkId: _alice, minutesAgo: 6);
      final b = demoText(2, 'Ok', own: true, minutesAgo: 5);
      d.groupList.add(demoFamily());
      d.groupLinesMap[demoGroupId(1)] = [a, b];
      (words, mine) = (a.id, b.id);
      view = GroupChatView(demoGroupId(1));
      open = (m) async {
        await m.refreshGroups();
        await m.loadGroupMessages(demoGroupId(1));
        m.openGroup(demoGroupId(1));
      };
    case _Chat.notes:
      final a = demoNote(1, _words, minutesAgo: 6);
      final b = demoNote(2, 'Ok', minutesAgo: 5);
      d.noteList.addAll([a, b]);
      (words, mine) = (a.id, b.id);
      view = const NotesChatView();
      open = (m) => m.refreshNotes();
  }
  final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)
    ..phone = layout == _Layout.phone;
  await m.connect();
  await open(m);
  t.view.physicalSize = layout == _Layout.phone ? const Size(390, 844) : const Size(1100, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(XApp(model: m, home: Scaffold(body: SafeArea(child: view))));
  await _settle(t);
  return _Case(chat, layout, m, d, words: words, mine: mine);
}

/// The rich text on screen that draws [words] (a message's), and the global centre of [words] in it.
(RenderParagraph, Offset) _glyphs(WidgetTester t, String words) {
  final found = find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(words));
  expect(found, findsWidgets, reason: 'no text on screen draws "$words"');
  final p = t.renderObject<RenderParagraph>(found.first);
  final at = p.text.toPlainText().indexOf(words);
  final box = p.getBoxesForSelection(TextSelection(baseOffset: at, extentOffset: at + words.length)).first;
  return (p, p.localToGlobal(box.toRect().center));
}

/// The message menu of the message that draws [words]: a long press on a phone, a right click on a computer.
Future<void> _menu(WidgetTester t, _Case c, String words) async {
  final (_, at) = _glyphs(t, words);
  if (c.phone) {
    await t.longPressAt(at);
  } else {
    await t.tapAt(at, buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
  }
  await t.pumpAndSettle();
  expect(_key('message-menu'), findsOneWidget, reason: '${c.chat.name}: the message menu');
}

/// The field's Send; on a phone with an empty field the button may be the microphone, so the field is filled first.
Future<void> _type(WidgetTester t, _Case c, String text) async {
  await t.enterText(_key(c.field), text);
  await t.pump();
}

Future<void> _send(WidgetTester t, _Case c) async {
  await t.tap(_key(c.send));
  await _settle(t);
  await t.pumpAndSettle();
}

/// Pastes [paths] into the chat's field, as the pasteboard's pictures arrive (the one way in every chat field has), and
/// waits until they have landed somewhere: the send review, the composer's chips, or the daemon.
Future<void> _paste(WidgetTester t, _Case c, List<String> paths) async {
  final scope = t.widget<PasteFilesScope>(find.byType(PasteFilesScope).first);
  // Not awaited: on a phone the paste returns once the send review is closed
  unawaited(scope.onFiles(paths));
  final link = c.contact?.linkId;
  await _until(
      t,
      () =>
          _key('review').evaluate().isNotEmpty ||
          (link != null && c.m.stagedOf(link).length == paths.length) ||
          c.sentFiles.length == paths.length);
}

Future<void> _run(WidgetTester t, _Feature f, _Case c, List<String> photos) async {
  final where = '${c.chat.name} on a ${c.layout.name}';
  switch (f) {
    case _Feature.mention:
      final (_, at) = _glyphs(t, '@leo_park');
      await t.tapAt(at);
      await t.pumpAndSettle();
      expect(c.m.selectedLinkId, _leo.linkId, reason: '$where: a tap on @leo_park opens Leo\'s chat');

    case _Feature.link:
      final (p, at) = _glyphs(t, _url);
      // No span of the address carries a recognizer: the words are the contact's data (SPEC §9)
      final start = p.text.toPlainText().indexOf(_url);
      var offset = 0;
      final taps = <String>[];
      p.text.visitChildren((s) {
        if (s is TextSpan) {
          final len = s.text?.length ?? 0;
          if (s.recognizer != null && offset < start + _url.length && offset + len > start) taps.add(s.text ?? '');
          offset += len;
        }
        return true;
      });
      expect(taps, isEmpty, reason: '$where: the web address is plain words');
      final before = c.m.selectedLinkId;
      await t.tapAt(at);
      await t.pumpAndSettle();
      expect(c.m.selectedLinkId, before, reason: '$where: a tap on the address opens nothing');

    case _Feature.reaction:
      await _menu(t, c, _url);
      expect(_key('reaction-bar'), findsOneWidget, reason: '$where: the reaction bar over the menu');
      await t.tap(_key('reaction-bar-👍'));
      await _settle(t);
      await t.pumpAndSettle();
      expect([for (final r in c.d.reactRequests) (r.id, r.emoji)], [(c.words, '👍')], reason: where);
      expect(_key('reaction-pill-${c.words}-👍'), findsOneWidget, reason: '$where: the reaction shows under it');

    case _Feature.edit:
      await _menu(t, c, 'Ok');
      await t.tap(_key('message-menu-edit'));
      await t.pumpAndSettle();
      expect(t.widget<TextField>(_key(c.field)).controller!.text, 'Ok', reason: '$where: Edit puts the words in');
      await _type(t, c, 'Ok, at eight');
      await _send(t, c);
      expect(find.textContaining('Ok, at eight'), findsOneWidget, reason: '$where: the message says the new words');
      expect(find.textContaining('edited'), findsOneWidget, reason: '$where: and says it was edited');

    case _Feature.delete:
      await _menu(t, c, 'Ok');
      await t.tap(_key('message-menu-deleteForMe'));
      await t.pumpAndSettle();
      if (_key('message-delete-me').evaluate().isNotEmpty) {
        await t.tap(_key('message-delete-me'));
        await t.pumpAndSettle();
      }
      await _settle(t);
      expect(find.byWidgetPredicate((w) => w is BubbleText && w.text == 'Ok'), findsNothing,
          reason: '$where: the message is gone');

    case _Feature.reply:
      await _menu(t, c, _url);
      await t.tap(_key('message-menu-reply'));
      await t.pumpAndSettle();
      await _type(t, c, 'Sure');
      await _send(t, c);
      final answer = find.byWidgetPredicate((w) => w is BubbleText && w.text == 'Sure');
      expect(answer, findsOneWidget, reason: '$where: the answer');
      expect(find.byType(QuoteInBubble), findsOneWidget, reason: '$where: the answer shows the quote');

    case _Feature.photos:
      // The words typed in the field before the paste are the photos' caption
      await _type(t, c, 'Dinner');
      await _paste(t, c, photos);
      expect(c.sentFiles, isEmpty, reason: '$where: pasted photos wait for Send');
      if (c.phone) {
        expect(_key('review'), findsOneWidget, reason: '$where: the send review over the pasted photos');
      }
      if (_key('review').evaluate().isNotEmpty) {
        expect(t.widget<TextField>(_key('review-caption')).controller!.text, 'Dinner',
            reason: '$where: the review\'s caption starts with the words typed in the chat');
        await t.tap(_key('review-send'));
      } else {
        // A computer's chat with a contact: the photos wait in the composer, with the words
        await t.tap(_key(c.send));
      }
      await _until(t, () => c.sentFiles.length >= photos.length && c.sentTexts.isNotEmpty);
      expect(c.sentFiles, [for (final p in photos) p.split('/').last], reason: '$where: one Send, in order');
      expect(c.sentTexts, ['Dinner'], reason: '$where: the words typed with them go once, after them');
      expect(t.widget<TextField>(_key(c.field)).controller!.text, isEmpty, reason: '$where: and leave the field');

    case _Feature.photoAndVoice:
      await _paste(t, c, photos.take(2).toList());
      expect(_key('review-mic'), findsOneWidget, reason: '$where: the microphone beside the review\'s Send');
      final g = await t.startGesture(t.getCenter(_key('review-mic')));
      await _settle(t, 120);
      await g.up();
      await _until(t, () => c.sentFiles.length >= 3);
      final sent = c.sentFiles;
      expect(sent.take(2), [for (final p in photos.take(2)) p.split('/').last], reason: '$where: the photos first');
      expect(sent, hasLength(3), reason: '$where: then the voice message, in the same Send');
      expect(sent.last, startsWith('voice-'), reason: where);
  }
}

void main() {
  late Directory dir;
  late List<String> photos;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('antenna-every-chat-');
    OutgoingStaging.instance = OutgoingStaging('${dir.path}/outgoing');
    final voice = FakeVoiceNotes();
    VoiceNotes.instance = voice;
    VoiceFolder.instance = VoiceFolder('${dir.path}/voice');
    PhoneComposerExtras.voice = voice;
    photos = [
      for (var i = 0; i < 3; i++)
        (File('${dir.path}/picked/IMG_00${i + 1}.png')..createSync(recursive: true)..writeAsBytesSync(plainPng(120, 90)))
            .path,
    ];
  });
  tearDown(() {
    OutgoingStaging.instance = null;
    VoiceNotes.instance = null;
    VoiceFolder.instance = null;
    PhoneComposerExtras.voice = null;
    dir.deleteSync(recursive: true);
  });

  for (final f in _Feature.values) {
    group('${f.name}:', () {
      for (final l in _Layout.values) {
        for (final c in _Chat.values) {
          if (!_applies(f, c, l)) continue;
          testWidgets('${c.name} chat on a ${l.name}', (t) async {
            final x = await _open(t, c, l);
            await _run(t, f, x, photos);
            await t.pumpWidget(const SizedBox());
          });
        }
      }
    });
  }

  // Where a feature does not apply, it is not half there: no reaction bar where the core keeps no reactions
  for (final l in _Layout.values) {
    for (final c in [_Chat.group, _Chat.notes]) {
      testWidgets('reaction: ${c.name} chat on a ${l.name} offers no reaction bar', (t) async {
        final x = await _open(t, c, l);
        await _menu(t, x, _url);
        expect(_key('reaction-bar'), findsNothing);
        await t.pumpWidget(const SizedBox());
      });
    }
  }
}
