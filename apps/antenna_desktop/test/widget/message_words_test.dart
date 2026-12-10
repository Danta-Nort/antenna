// SPDX-License-Identifier: AGPL-3.0-only
// One source for what a message is in words: the chat list's row, the phone's notifications built here (Android: the
// core's notices, and the app's own) and the iPhone's extension (its Localizable.strings, in the Runner and in the
// extension) say a photo, a video, a voice message, a file and a request in the same words, and name who wrote in which
// chat the same way.

import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/phone/android_phone.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/ui/home/chat_menu.dart' show noticeGlance;
import 'package:antenna_desktop/ui/home/contact_list.dart' show fileWords;
import 'package:antenna_desktop/ui/message_words.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fixtures.dart';

final en = l10nFor('en');

FileInfo _file(String name, String mime, {int? durationMs}) => FileInfo(
      id: hex(0xF11E7, 32),
      contact: emily.label,
      linkId: emily.linkId,
      direction: 'in',
      name: name,
      size: 105553,
      blake3: hex(0xB3, 64),
      state: 'received',
      createdMs: 0,
      mime: mime,
      senderMime: mime,
      media: durationMs == null ? null : FileMediaInfo(width: 0, height: 0, durationMs: durationMs),
    );

String _cap(String s) => s[0].toUpperCase() + s.substring(1);

/// `"KEY" = "value";` pairs of a Localizable.strings file.
Map<String, String> _strings(String path) => {
      for (final m in RegExp(r'"([A-Z_]+)" = "((?:[^"\\]|\\.)*)";').allMatches(File(path).readAsStringSync()))
        m.group(1)!: m.group(2)!.replaceAll(r'\"', '"').replaceAll(r'\\', r'\'),
    };

void main() {
  test("every notice kind's body is the chat list row's words for the same message", () {
    // (the core's notice, the file the row shows for the same message)
    final cases = [
      (const BackgroundNotice(kind: 'voice'), _file('voice-1.m4a', 'audio/mp4')),
      (const BackgroundNotice(kind: 'voice', durationMs: 7400), _file('voice-2.m4a', 'audio/mp4', durationMs: 7400)),
      (const BackgroundNotice(kind: 'photo'), _file('IMG_0001.HEIC', 'image/heic')),
      (const BackgroundNotice(kind: 'photo'), _file('IMG_0002.jpg', 'image/jpeg')),
      (const BackgroundNotice(kind: 'video'), _file('IMG_0003.MOV', 'video/quicktime')),
      // A video message (D-213): the core keeps the kind `video` and marks it, so an older app still says "Video"
      (const BackgroundNotice(kind: 'video', videoNote: true), _file('circle-1.mp4', 'video/mp4')),
      (const BackgroundNotice(kind: 'video', videoNote: true, durationMs: 12000),
          _file('circle-2.mp4', 'video/mp4', durationMs: 12000)),
      (const BackgroundNotice(kind: 'file', name: 'plan.pdf'), _file('plan.pdf', 'application/pdf')),
    ];
    for (final (n, f) in cases) {
      expect(AndroidPhone.glance(en, n), _cap(fileWords(en, f)), reason: '${n.kind} ${f.name}');
      expect(fileKind(f.mime!), n.kind, reason: 'the core and the row tell the kind by the same rule');
    }
    // The app's own notification (the history line: a name, no type) says the same
    expect(noticeGlance(en, 'file', 'voice-20261203-124446.m4a'), en.composerVoice);
    expect(noticeGlance(en, 'file', 'IMG_0001.HEIC'), en.notifyPhoto);
    expect(noticeGlance(en, 'file', 'circle-20261203-101500.mp4'), en.composerVideoNote);
    expect(AndroidPhone.glance(en, const BackgroundNotice(kind: 'video', videoNote: true, durationMs: 12000)),
        '${en.composerVideoNote} 0:12');
    expect(AndroidPhone.glance(en, const BackgroundNotice(kind: 'video')), en.notifyVideo,
        reason: 'a plain video stays "Video"');
    // A file by its title, never its format (D-220)
    expect(noticeGlance(en, 'file', 'contract.pdf'), _cap(en.listPreviewFile('contract')));
  });

  test('every notice kind says what it is; only a notice with nothing to say is "New message"', () {
    for (final kind in ['photo', 'video', 'voice', 'file', 'request', 'message_request', 'ok', 'call', 'missed_call']) {
      final body = AndroidPhone.glance(en, BackgroundNotice(kind: kind, title: 'Anna'));
      expect(body, isNot(en.notifyNewMessage), reason: kind);
      expect(body, isNotEmpty, reason: kind);
    }
    expect(AndroidPhone.glance(en, const BackgroundNotice(kind: 'wake', title: 'Anna')), en.ringTitleWake('Anna'));
    expect(AndroidPhone.glance(en, const BackgroundNotice(kind: 'text', text: 'hi')), 'hi');
    expect(AndroidPhone.glance(en, const BackgroundNotice()), en.notifyNewMessage);
  });

  test('the title says who in which chat: a person, a group, a group member who is not a contact, an agent', () {
    String t({String? title, String? group, String? agent}) =>
        noticeTitle(en, title: title, group: group, agent: agent, fallback: en.notifyMessageTitle);
    expect(t(title: 'Anna'), 'Anna');
    expect(t(title: 'Anna', group: 'Family'), en.notifyInGroup('Anna', 'Family'));
    expect(t(group: 'Family'), 'Family');
    expect(t(title: 'Anna', agent: 'Helper'), en.chatAgentTitle('Anna', 'Helper'));
    expect(t(), en.notifyMessageTitle, reason: "the owner's choice hides the name");
    final report = BackgroundReport.parse(jsonEncode({
      'outcome': 'done',
      'notices': [
        {'title': 'Anna', 'group': 'Family', 'kind': 'voice', 'duration_ms': 7400, 'thread': '0011223344556677'},
        {'title': 'Anna', 'agent': 'Helper', 'kind': 'file', 'name': 'plan.pdf'},
        {'title': 'Anna', 'kind': 'video', 'video_note': true, 'duration_ms': 12000},
      ],
    }))!;
    expect([report.notices[2].videoNote, report.notices[2].durationMs], [true, 12000]);
    expect(report.notices[0].videoNote, isFalse);
    expect([report.notices[0].group, report.notices[0].durationMs], ['Family', 7400]);
    expect([report.notices[1].agent, report.notices[1].name], ['Helper', 'plan.pdf']);
  });

  test("the iPhone's strings are the app's words, in every language, in the Runner and the extension", () {
    const ios = {
      'de': 'de', 'en': 'en', 'es': 'es', 'fr': 'fr', 'hi': 'hi', 'it': 'it', 'ja': 'ja', 'ko': 'ko', 'pl': 'pl', //
      'pt': 'pt', 'ru': 'ru', 'tr': 'tr', 'uk': 'uk', 'zh-Hans': 'zh',
    };
    for (final MapEntry(key: dir, value: lang) in ios.entries) {
      final l = l10nFor(lang);
      final want = {
        'NEW_MESSAGE': l.notifyNewMessage,
        'NOTIFY_PHOTO': l.notifyPhoto,
        'NOTIFY_VIDEO': l.notifyVideo,
        'NOTIFY_FILE': l.notifyFile,
        'NOTIFY_REQUEST': l.notifyFileRequest,
        'NOTIFY_VOICE': l.composerVoice,
        'NOTIFY_VIDEO_NOTE': l.composerVideoNote,
        'NOTIFY_FILE_NAMED': _cap(l.listPreviewFile('%@')),
        'NOTIFY_MESSAGE_REQUEST': l.notifyMessageRequest,
        'NOTIFY_IN_GROUP': l.notifyInGroup(r'%1$@', r'%2$@'),
        'NOTIFY_AGENT': l.chatAgentTitle(r'%1$@', r'%2$@'),
        'NOTIFY_OK': l.wakeLineOkIn('%@'),
        'NOTIFY_OK_ANY': l.notifyOkAny,
      };
      for (final target in ['Runner', 'AntennaNotify']) {
        final got = _strings('ios/$target/$dir.lproj/Localizable.strings');
        for (final MapEntry(:key, :value) in want.entries) {
          expect(got[key], value, reason: '$target $dir $key');
        }
      }
    }
  });

  test("the share extension's strings are the app's, in every language (T-35)", () {
    const ios = {
      'de': 'de', 'en': 'en', 'es': 'es', 'fr': 'fr', 'hi': 'hi', 'it': 'it', 'ja': 'ja', 'ko': 'ko', 'pl': 'pl', //
      'pt': 'pt', 'ru': 'ru', 'tr': 'tr', 'uk': 'uk', 'zh-Hans': 'zh',
    };
    final dirs = {
      for (final d in Directory('ios/AntennaShare').listSync().whereType<Directory>())
        if (d.path.endsWith('.lproj')) d.path.split('/').last.replaceAll('.lproj', ''),
    };
    expect(dirs, ios.keys.toSet(), reason: 'the same languages as the app');
    for (final MapEntry(key: dir, value: lang) in ios.entries) {
      final l = l10nFor(lang);
      expect(_strings('ios/AntennaShare/$dir.lproj/Localizable.strings'), {
        'SHARE_PREPARING': l.shareExtPreparing,
        'SHARE_OPEN_APP': l.shareExtOpenApp,
        'SHARE_FAILED': l.shareExtFailed,
        'SHARE_DONE': l.shareExtDone,
      }, reason: dir);
    }
  });
}
