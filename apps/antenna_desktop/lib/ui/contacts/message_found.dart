// SPDX-License-Identifier: AGPL-3.0-only
// Message to someone found by their @name (D-204): one action for every screen that finds people ("Add contact", the
// Chats search). Someone here already gets their chat (D-193); someone pending (not reachable yet) their pending chat
// (D-190); anyone else is added at level 2 after the owner confirms, and the request goes with the first message.
// Where the chat opens is the screen's business: this says which chat it is.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../app_scope.dart';
import '../security/owner_confirm.dart';
import 'contacts_text.dart';
import 'found_person.dart';

/// Where Message to a found person led.
sealed class FoundOutcome {
  const FoundOutcome();
}

/// Their chat is selected: the screen shows it.
final class FoundChat extends FoundOutcome {
  const FoundChat();
}

/// A pending contact [id] (not reachable yet): on a phone its own chat, where the first messages go at once (D-190).
final class FoundPending extends FoundOutcome {
  const FoundPending(this.id);
  final String id;
}

/// The add did not go through: [text] says why, in words.
final class FoundFailed extends FoundOutcome {
  const FoundFailed(this.text);
  final String text;
}

/// The person a lookup found, as the window knows them: their contact when they are here (D-193), and a drawn picture
/// only when the window's catalog has it.
FoundPerson foundPerson(BuildContext context, UsernameLookup hit) {
  final m = AppScope.read(context);
  final c = switch (hit.linkId) { final id? => m.contactById(id), null => null };
  return FoundPerson.of(hit, contact: c, knowsDrawn: (id) => m.pictureCatalog?.knows(id) ?? false);
}

/// The found person's profile; its Message leads to their chat. [pendingChat]: someone already pending opens their
/// pending chat (a phone); otherwise they are added as anyone new, through [add] ([addFoundName] by default). `null`:
/// the profile was closed, or the add was cancelled.
Future<FoundOutcome?> messageFound(BuildContext context, UsernameLookup hit,
    {bool pendingChat = false, Future<FoundOutcome?> Function(String name)? add}) async {
  final p = foundPerson(context, hit);
  if (!await showFoundProfile(context, p) || !context.mounted) return null;
  if (p.contact case final c?) {
    await AppScope.read(context).select(c.linkId);
    return const FoundChat();
  }
  if (hit.pending case final id? when pendingChat) return FoundPending(id);
  return add != null ? add(hit.username) : addFoundName(context, hit.username);
}

/// Adds the owner of `@name` [name] at level 2 once the owner confirms, selects the new contact and says so in a toast.
/// [busy] is told while the daemon works (not while the password prompt is open). `null`: cancelled.
Future<FoundOutcome?> addFoundName(BuildContext context, String name, {ValueChanged<bool>? busy}) async {
  final m = AppScope.read(context);
  final l = context.l;
  Reply? added;
  final myName = requestName(context);
  final (done, err) = await confirmOwner(
    context,
    action: l.addContactAction('@$name'),
    cli: 'antenna add @$name',
    run: (auth) async {
      busy?.call(true);
      final (r, e) = await m.addByUsername(name, trust: 2, auth: auth, myName: myName);
      added = r;
      return e;
    },
  );
  busy?.call(false);
  if (err != null) return FoundFailed(describeContactsError(l, err, name: '@$name'));
  final r = added;
  if (!done || r == null || !context.mounted) return null;
  if (r case LinkedReply(:final linkId) when linkId.isNotEmpty && m.contactById(linkId) != null) await m.select(linkId);
  if (!context.mounted) return null;
  ScaffoldMessenger.maybeOf(context)
      ?.showSnackBar(SnackBar(content: Text(r is PendingReply ? l.addContactPending('@$name') : l.addContactSent('@$name'))));
  return r is PendingReply ? FoundPending(r.info.id) : const FoundChat();
}
