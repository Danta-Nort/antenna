// SPDX-License-Identifier: AGPL-3.0-only
// Every person on screen is drawn by `PersonAvatar` (lib/ui/widgets/person_avatar.dart), so the same person looks the
// same everywhere (class C: T-8, T-15, T-16, T-24). A screen that builds an `XAvatar` of its own, with its own picture
// lookup, is how Support came to show "AS", a request no picture and a header the wrong mark. This fails on any direct
// `XAvatar(` outside the shared widget and the places below, which draw something that is not a contact: an agent (its
// pictures follow their own rule, D-UI-18), the owner's own picture, a group, a picture to choose.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Files that may build an `XAvatar` directly, how many times, and why.
const _exempt = <String, (int, String)>{
  'lib/ui/widgets/badges.dart': (1, 'the widget itself'),
  'lib/ui/widgets/person_avatar.dart': (1, 'the one avatar of a person'),
  'lib/ui/groups/group_rows.dart': (1, 'a group (GroupAvatar)'),
  'lib/ui/notes/notes_chat.dart': (1, "Note to Self: the owner's own picture"),
  'lib/ui/agents/agent_map_widgets.dart': (1, "the owner's own node on the map"),
  'lib/ui/agents/agent_connect_dialog.dart': (1, "the owner's own node in the connect dialog"),
  'lib/ui/agents/agents_tab.dart': (1, 'a drawn picture to choose for a new assistant'),
  'lib/ui/pictures/picture_picker.dart': (1, "one of the owner's agents, in its picture picker"),
  'lib/ui/home/contact_list.dart': (1, "one of the owner's agents in the chat list"),
  'lib/ui/chat/local_chat_view.dart': (3, "one of the owner's agents on this computer"),
  'lib/ui/agents/local_models_card.dart': (1, "one of the owner's local-model agents"),
  'lib/ui/agents/agents_dialog.dart': (1, "one of the owner's agents"),
  'lib/ui/code/start_agent_dialog.dart': (1, "one of the owner's agents started in Code mode"),
  'lib/ui/approvals/question_card.dart': (1, "one of the owner's agents asking a question"),
  'lib/ui/approvals/approval_card.dart': (2, 'the agent asking for approval'),
  'lib/ui/approvals/approver_notes.dart': (1, 'the agent that approved'),
  'lib/ui/agents/approvers_panel.dart': (1, 'an approver agent'),
  'lib/ui/devices/device_request.dart': (1, 'the agent asking on a device'),
  'lib/ui/devices/device_card.dart': (1, "an agent on one of the owner's computers"),
  'lib/ui/agents/agents_page.dart': (1, "a contact's agent on the Agents page"),
};

/// `XAvatar(` as a call or a constructor, not inside a longer name.
final _call = RegExp(r'(?<![A-Za-z0-9_])XAvatar\(');

/// The direct `XAvatar(` uses under [root], by file (relative to the app), outside comments.
Map<String, int> directAvatars(Directory root) {
  final found = <String, int>{};
  for (final f in root.listSync(recursive: true).whereType<File>()) {
    if (!f.path.endsWith('.dart')) continue;
    var n = 0;
    for (final line in f.readAsLinesSync()) {
      final code = line.trimLeft();
      if (code.startsWith('//')) continue;
      n += _call.allMatches(code).length;
    }
    if (n > 0) found[f.path.replaceAll(r'\', '/')] = n;
  }
  return found;
}

/// What is wrong with [found] against [_exempt]: a file not on the list, or more uses than it may have.
List<String> violations(Map<String, int> found) => [
      for (final MapEntry(key: path, value: n) in found.entries)
        if (_exempt[path] case final e?)
          if (n > e.$1) '$path: $n direct XAvatar( (at most ${e.$1}: ${e.$2}); use PersonAvatar' else ...[]
        else
          '$path: $n direct XAvatar(; a person is drawn with PersonAvatar (or add the file to the exempt list with why)',
    ];

void main() {
  test('every person is drawn with PersonAvatar: no XAvatar( outside the shared widget and the exempt places', () {
    final found = directAvatars(Directory('lib'));
    expect(found, isNotEmpty, reason: 'the scan reads lib/ (run from apps/antenna_desktop)');
    expect(violations(found), isEmpty);
  });

  test('the exempt list stays exact: a place that no longer draws an XAvatar leaves it', () {
    final found = directAvatars(Directory('lib'));
    expect([for (final MapEntry(key: path, value: e) in _exempt.entries) if ((found[path] ?? 0) != e.$1) path], isEmpty);
  });

  test('the check catches a new screen that builds its own avatar, and one more in an exempt file', () {
    expect(violations({'lib/ui/new/screen.dart': 1}), hasLength(1));
    expect(violations({'lib/ui/chat/local_chat_view.dart': 4}), hasLength(1));
    expect(violations({'lib/ui/chat/local_chat_view.dart': 3}), isEmpty);
  });
}
