// SPDX-License-Identifier: AGPL-3.0-only
// The result of "Find by username" (D-204), as Telegram's and Signal's search by username: one row under the field
// with the person's picture, name and @name, and a tap opens their profile with one big Message button. Someone not
// here yet shows what their directory profile says (D-207), when they show one: their own name, picture and the Agent
// mark, as Telegram shows a public profile; without one, their @name with its initials, and their own name and picture
// arrive over the link once there is one (D-185, D-115). Someone already here shows as the contact they are (their
// name, picture and the Agent mark), and Message opens that chat (D-193).

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/pictures.dart';
import '../../theme/x_theme.dart';
import '../widgets/badges.dart';
import '../widgets/contact_name.dart';
import '../widgets/inset_group.dart' show insetPageColor;
import '../widgets/person_avatar.dart';
import '../widgets/sheet_close.dart';
import '../widgets/username_line.dart';

/// Someone "Find by username" found: their canonical [username], and the [contact] when they are here already;
/// otherwise what their directory profile says (D-207): [display], [kind] and [picture].
final class FoundPerson {
  const FoundPerson(this.username, {this.contact, this.display, this.kind, this.picture});

  /// From a lookup's answer; [knowsDrawn] says whether the window's catalog has a drawn picture.
  factory FoundPerson.of(UsernameLookup hit, {ContactInfo? contact, bool Function(String id)? knowsDrawn}) {
    final ShownPicture? picture = switch ((hit.picture, hit.drawn)) {
      (final bytes?, _) => PhotoPicture('found-${hit.username}', bytes),
      (null, final id?) when knowsDrawn?.call(id) ?? false => DrawnPicture(id),
      _ => null,
    };
    return FoundPerson(hit.username, contact: contact, display: hit.display, kind: hit.kind, picture: picture);
  }

  /// Without the `@`, lower case.
  final String username;

  /// The person's contact here (D-193), whose name, picture and kind are shown.
  final ContactInfo? contact;

  /// The name they give themselves in their directory profile: their own word, shown like a contact's own name.
  final String? display;

  /// `person` or `agent`, from the directory profile.
  final String? kind;

  /// The directory profile's picture (the daemon's JPEG, or a drawn one the catalog has).
  final ShownPicture? picture;

  bool get agent => switch (contact) { final c? => c.peerKind == 'agent', null => kind == 'agent' };

  /// What the directory profile adds for someone not here yet.
  bool get hasProfile => contact == null && (display != null || picture != null);
}

/// The name a found person shows: the contact's name when they are here, else the name their profile gives, else
/// their @name.
String _title(AppLocalizations l, FoundPerson p) => switch (p.contact) {
      final c? => contactName(l, c),
      null => p.display ?? '@${p.username}',
    };

Widget _avatar(BuildContext context, FoundPerson p, double size) => PersonAvatar.found(p, size: size);

/// The Agent mark: the contact's when they are here, else the one their profile claims.
Widget _kindTag(BuildContext context, FoundPerson p) => switch (p.contact) {
      final c? => PeerKindTag(c),
      null => AgentTag(context.l.peerKindAgent, tip: context.l.peerKindAgentTip, key: const Key('found-agent')),
    };

/// The row under the field: picture, name, @name (or "In your contacts"), the Agent mark; a tap opens the profile.
class FoundCard extends StatelessWidget {
  const FoundCard(this.person, {super.key, required this.onTap});
  final FoundPerson person;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final c = person.contact;
    final title = _title(l, person);
    final sub = switch (c) {
      null => title == '@${person.username}' ? null : '@${person.username}',
      _ => title == '@${person.username}' ? l.foundInContacts : '@${person.username}',
    };
    return Material(
      color: XColors.bg0,
      borderRadius: BorderRadius.circular(XRadius.l),
      child: InkWell(
        key: const Key('add-found-card'),
        borderRadius: BorderRadius.circular(XRadius.l),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          child: Row(children: [
            _avatar(context, person, 48),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title,
                    key: const Key('add-found-name'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: XText.body.copyWith(fontWeight: FontWeight.w600)),
                if (sub != null) Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.bodyDim),
              ]),
            ),
            if (person.agent) ...[const SizedBox(width: 8), _kindTag(context, person)],
            Icon(Icons.chevron_right_rounded, color: XColors.textMute),
          ]),
        ),
      ),
    );
  }
}

/// The found person's profile as a sheet: the picture, the name, the @name (a tap copies it), the Agent mark, and one
/// big Message button. `true` when Message was tapped.
Future<bool> showFoundProfile(BuildContext context, FoundPerson p) async {
  final r = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: insetPageColor,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(XRadius.xxl))),
    builder: (_) => FoundProfileSheet(p),
  );
  return r ?? false;
}

class FoundProfileSheet extends StatelessWidget {
  const FoundProfileSheet(this.person, {super.key});
  final FoundPerson person;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final c = person.contact;
    // A short sheet; it scrolls only when a large text size makes it taller than the screen
    return SingleChildScrollView(
      key: const Key('found-profile'),
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        const Align(alignment: Alignment.centerRight, child: SheetCloseButton()),
        Center(child: _avatar(context, person, 96)),
        const SizedBox(height: 12),
        // Someone here, or someone whose profile gives a name: that name over their @name. Otherwise the @name is
        // the name (no second copy of it)
        if (c != null || person.display != null)
          Text(_title(l, person),
              key: const Key('found-profile-name'),
              textAlign: TextAlign.center,
              style: XText.h2.copyWith(fontWeight: FontWeight.w700)),
        Center(child: UsernameLine(person.username, key: const Key('found-profile-username'))),
        if (person.agent) ...[const SizedBox(height: 8), Center(child: _kindTag(context, person))],
        if (c == null && !person.hasProfile) ...[
          const SizedBox(height: 8),
          Text(l.foundNameLater,
              key: const Key('found-profile-later'), textAlign: TextAlign.center, style: XText.bodyDim),
        ],
        const SizedBox(height: 24),
        FilledButton.icon(
          key: const Key('found-message'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: () => Navigator.of(context).pop(true),
          icon: const Icon(Icons.chat_bubble_outline_rounded),
          label: Text(l.foundMessage),
        ),
      ]),
    );
  }
}

