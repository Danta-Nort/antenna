// SPDX-License-Identifier: AGPL-3.0-only
// The one avatar of a person (a contact, someone found by @name, a message request's sender, a contact being added):
// every screen that shows someone draws them with [PersonAvatar], so the same person looks the same everywhere (the
// chat list, the chat header, search, a request, the long-press preview, the group pickers and members, the calls
// list, the call and ring screens, the notices). Its sources, in one place: the contact's name as the app shows it
// (D-185), the picture the contact announced (CONTROL §28, `pictureOfContact`, drawn or a photo the daemon rebuilt),
// the agent mark when the daemon says the contact's side is an agent (`peer_kind`), the Antenna mark for the built-in
// Support contact whatever picture it announced (D-180), and before someone is a contact what their directory profile
// says (D-207: their own name, kind and picture, a drawn one only when the catalog has it). The widget reads the model
// itself, so a picture, a name or Support that arrives later shows on every screen at once, without a restart.
//
// Not a person, so not drawn here: the owner's own picture and their agents' (`pictureOfMine`), a contact's agent in a
// conversation (`AgentAvatar`, D-UI-18), a group (`GroupAvatar`). `test/widget/person_avatar_lint_test.dart` keeps
// every other `XAvatar` out of the screens.

import 'package:flutter/widgets.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/app_model.dart';
import '../../state/pictures.dart';
import '../../state/support_contact.dart';
import '../app_scope.dart';
import '../contacts/found_person.dart';
import 'badges.dart';
import 'contact_name.dart';

/// What a person's avatar shows: the name its initials come from, the marks, and the picture.
@immutable
final class PersonLook {
  const PersonLook(this.name, {this.agent = false, this.support = false, this.picture});

  /// The name as the screen shows it (the initials when there is no picture).
  final String name;

  /// The daemon says their side is an agent: the Antenna mark, or the agent badge on their picture.
  final bool agent;

  /// The built-in Support contact: the Antenna mark, never a picture.
  final bool support;

  /// The picture the window may draw.
  final ShownPicture? picture;
}

/// The look of contact [c] as the model [m] knows it now; [fallback] when they announced no picture (a listed agent's
/// icon from the agent catalog).
PersonLook contactLook(AppLocalizations l, AppModel? m, ContactInfo c, {ShownPicture? fallback}) => PersonLook(
      contactName(l, c),
      agent: c.peerKind == 'agent',
      support: isSupportContact(c),
      picture: m?.pictureOfContact(c.linkId) ?? fallback,
    );

/// The look of someone "Find by @name" found: the contact they are when here, else their directory profile.
PersonLook foundLook(AppLocalizations l, AppModel? m, FoundPerson p) {
  final c = p.contact;
  if (c != null) return contactLook(l, m, m?.contactById(c.linkId) ?? c);
  return PersonLook(p.display ?? p.username,
      agent: p.agent, support: p.username == supportUsername, picture: p.picture);
}

/// Who a [PersonAvatar] shows.
sealed class _Who {
  const _Who();
}

final class _Contact extends _Who {
  const _Contact(this.c, this.fallback);
  final ContactInfo c;
  final ShownPicture? fallback;
}

final class _Link extends _Who {
  const _Link(this.linkId, this.name);
  final String? linkId;
  final String name;
}

final class _Label extends _Who {
  const _Label(this.label, this.name);
  final String label;
  final String? name;
}

final class _Found extends _Who {
  const _Found(this.p);
  final FoundPerson p;
}

final class _Request extends _Who {
  const _Request(this.r);
  final RequestInfo r;
}

final class _Pending extends _Who {
  const _Pending(this.p);
  final PendingInfo p;
}

/// A person's avatar, the same on every screen.
class PersonAvatar extends StatelessWidget {
  /// Contact [c] (read again from the model, so a new name or kind shows at once). [fallback]: a picture for when
  /// they announced none.
  PersonAvatar(ContactInfo c, {super.key, this.size = 40, this.presence, ShownPicture? fallback})
      : _who = _Contact(c, fallback);

  /// The contact of link [linkId]; someone who is not (or no longer) a contact, or no link, shows [name]'s initials
  /// (a call, a ring, a group's member).
  PersonAvatar.link(String? linkId, {super.key, required String name, this.size = 40, this.presence})
      : _who = _Link(linkId, name);

  /// The contact labelled [label] (a bubble, an approval or the agent map names a contact by its label); without such
  /// a contact, the initials of [name] (or the label).
  PersonAvatar.label(String label, {super.key, String? name, this.size = 40, this.presence})
      : _who = _Label(label, name);

  /// Someone "Find by @name" found (D-204, D-207).
  PersonAvatar.found(FoundPerson p, {super.key, this.size = 40}) : _who = _Found(p), presence = null;

  /// The sender of message request [r]: with a proven `@name`, what their directory profile says (D-207), or the
  /// contact they are when here already; else the initials of the name they gave.
  PersonAvatar.request(RequestInfo r, {super.key, this.size = 40}) : _who = _Request(r), presence = null;

  /// A contact being added that could not be reached yet; Support, while it is being added, already has its mark.
  PersonAvatar.pending(PendingInfo p, {super.key, this.size = 40}) : _who = _Pending(p), presence = null;

  final _Who _who;
  final double size;

  /// `true`: online, `false`: offline, `null`: not shown.
  final bool? presence;

  /// What this avatar shows, as the model [m] knows it now.
  PersonLook lookOf(AppLocalizations l, AppModel? m) => switch (_who) {
        _Contact(:final c, :final fallback) => contactLook(l, m, m?.contactById(c.linkId) ?? c, fallback: fallback),
        _Link(:final linkId, :final name) => switch (linkId == null ? null : m?.contactById(linkId)) {
            final c? => contactLook(l, m, c),
            null => PersonLook(name),
          },
        _Label(:final label, :final name) => switch (m?.contacts.where((c) => c.label == label).firstOrNull) {
            final c? => contactLook(l, m, c),
            null => PersonLook(name ?? label),
          },
        _Found(:final p) => foundLook(l, m, p),
        _Request(:final r) => _requestLook(l, m, r),
        _Pending(:final p) => PersonLook(p.contact.trim(), support: isSupportPending(p)),
      };

  static PersonLook _requestLook(AppLocalizations l, AppModel? m, RequestInfo r) {
    final name = r.username;
    final hit = name == null ? null : m?.directoryProfile(name);
    if (hit == null) return PersonLook(r.name.trim());
    final c = switch (hit.linkId) { final id? => m?.contactById(id), null => null };
    if (c != null) return contactLook(l, m, c);
    final p = FoundPerson.of(hit, knowsDrawn: (id) => m?.pictureCatalog?.knows(id) ?? false);
    // The name they gave in the request is the one the request shows, so its initials are too
    return PersonLook(r.name.trim(), agent: p.agent, support: p.username == supportUsername, picture: p.picture);
  }

  @override
  Widget build(BuildContext context) {
    // Depends on the model: a picture, a name or a kind that arrives later redraws every avatar of the person
    final look = lookOf(context.l, AppScope.maybeOf(context));
    return XAvatar(look.name,
        size: size, presence: presence, agent: look.agent, support: look.support, picture: look.picture);
  }
}
