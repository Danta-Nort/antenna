// SPDX-License-Identifier: AGPL-3.0-only
// A chat row says what a file message is the way a messenger does (T-25): "Voice message 0:07", "Photo", "Video", or
// the file's name; never the daemon's history line `file: <name> (<size> bytes, <mime>, blake3 …)`, also when the
// window does not know the file (only its line).

import 'package:antenna_desktop/l10n/l10n.dart';
import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/app_model.dart';
import 'package:antenna_desktop/ui/app.dart';
import 'package:antenna_desktop/ui/home/contact_list.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_daemon.dart';
import '../support/file_fixtures.dart';
import '../support/fixtures.dart';

final en = l10nFor('en');

FileInfo _file(String name, String mime, {String direction = 'out', FileMediaInfo? media}) => FileInfo(
      id: hex(0xF11E7, 32),
      contact: emily.label,
      linkId: emily.linkId,
      direction: direction,
      name: name,
      size: 105553,
      blake3: hex(0xB3, 64),
      state: 'sent',
      createdMs: ms(ago(minutes: 1)),
      senderMime: mime,
      messageId: hex(0x5E7, 32),
      media: media,
    );

void main() {
  test('a voice message, a photo and a video in words; any other file by its name', () {
    expect(fileWords(en, _file('voice-20261203-124446.m4a', 'audio/mp4')), en.composerVoice);
    const long = FileMediaInfo(width: 0, height: 0, durationMs: 7400);
    expect(fileWords(en, _file('voice-1.m4a', 'audio/mp4', media: long)), '${en.composerVoice} 0:07');
    expect(fileWords(en, _file('IMG_0001.HEIC', 'image/heic')), en.notifyPhoto);
    expect(fileWords(en, _file('IMG_0002.MOV', 'video/quicktime')), en.notifyVideo);
    // By its title, never its format (D-220)
    expect(fileWords(en, _file('contract.pdf', 'application/pdf')), en.listPreviewFile('contract'));
  });

  testWidgets('a sent voice message the window knows only by its history line reads "You: Voice message"', (t) async {
    final voice = _file('voice-20261203-124446.m4a', 'audio/mp4');
    final history = demoHistory();
    history[emily.linkId] = [...history[emily.linkId]!, fileMsg(99, voice, ago(minutes: 1))];
    final d = FakeDaemon(contacts: demoContacts(), history: history);
    final m = AppModel(connector: (_) => d, socketPath: d.socketPath, live: false, clock: () => fixedNow)..phone = true;
    await m.connect();
    expect(m.fileByMessage(voice.messageId!), isNull, reason: 'the daemon lists only received files');
    await t.pumpWidget(XApp(model: m, home: const Scaffold(body: ContactList())));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text(en.listPreviewYou(en.composerVoice)), findsOneWidget);
    expect(find.textContaining('file: voice-'), findsNothing);
  });
}
