// SPDX-License-Identifier: AGPL-3.0-only
// An `@name` in a message is a way to a person, as in Telegram (the maintainer, through Support, 2026-12-01: when I
// mention someone, a tap should take me to that person). A tap opens the chat when the name is
// one of the owner's contacts, else "Add contact" with the name filled in; nothing is looked up before the tap, and the
// text stays plain text (SPEC §9: no links or markup from a contact). Addresses, mail and URLs are not mentions.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../app_scope.dart';
import '../contacts/add_contact.dart';
import '../home/contact_list.dart' show OpenChatScope;

/// An `@name` as people write it: 5–32 of letters, digits and `_`, a letter first (CONTACTS §7.1), not inside a word or
/// a mail address.
final mentionPattern = RegExp(r'(?<![A-Za-z0-9_@.])@([A-Za-z][A-Za-z0-9_]{4,31})(?![A-Za-z0-9_@])');

/// The text with each mention as a tappable span ([recognizer] makes one per mention); `null` when there is none.
List<InlineSpan>? mentionSpans(String text, TextStyle mentionStyle, GestureRecognizer Function(String name) recognizer) {
  final matches = mentionPattern.allMatches(text).toList();
  if (matches.isEmpty) return null;
  final out = <InlineSpan>[];
  var at = 0;
  for (final m in matches) {
    if (m.start > at) out.add(TextSpan(text: text.substring(at, m.start)));
    out.add(TextSpan(text: m[0], style: mentionStyle, recognizer: recognizer(m[1]!.toLowerCase())));
    at = m.end;
  }
  if (at < text.length) out.add(TextSpan(text: text.substring(at)));
  return out;
}

/// A tapped `@name`: the chat with that contact, or "Add contact" with the name.
Future<void> openMention(BuildContext context, String name) async {
  final m = AppScope.read(context);
  for (final c in m.contacts) {
    if (c.username?.toLowerCase() == name) {
      await m.select(c.linkId);
      if (context.mounted) OpenChatScope.maybeOf(context)?.call();
      return;
    }
  }
  if (!context.mounted) return;
  await openAddContact(context, username: name, legacy: () async {});
}
