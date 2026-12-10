// SPDX-License-Identifier: AGPL-3.0-only
// How close a contact is to the owner (x-control/9, CONTROL §42, docs/proposals/CIRCLES.md §2, D-174; experimental):
// five rows, one plain line each, and one tap changes the level at once (an owner command without the password: it
// decides what the person may do to the owner's attention, never what their agents may do). Shown only for an
// accepted contact of a daemon that reports levels; a request or a pending contact has none.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/messages.dart' show describeError;
import '../app_scope.dart';
import '../widgets/badges.dart';
import '../widgets/dialog_shell.dart';
import 'phone_card.dart' show LevelRow;

/// The level's name.
String closenessName(AppLocalizations l, String level) => switch (level) {
      Closeness.blocked => l.closenessBlocked,
      Closeness.limited => l.closenessLimited,
      Closeness.close => l.closenessClose,
      Closeness.family => l.closenessFamily,
      _ => l.closenessNormal,
    };

/// What the level does, in one line.
String closenessLine(AppLocalizations l, String level) => switch (level) {
      Closeness.blocked => l.closenessBlockedLine,
      Closeness.limited => l.closenessLimitedLine,
      Closeness.close => l.closenessCloseLine,
      Closeness.family => l.closenessFamilyLine,
      _ => l.closenessNormalLine,
    };

class ClosenessSection extends StatefulWidget {
  const ClosenessSection(this.c, {super.key});
  final ContactInfo c;

  @override
  State<ClosenessSection> createState() => _ClosenessSectionState();
}

class _ClosenessSectionState extends State<ClosenessSection> {
  Object? _error;

  Future<void> _set(String level) async {
    final m = AppScope.read(context);
    setState(() => _error = null);
    final err = await m.setCloseness(widget.c.linkId, level);
    if (mounted) setState(() => _error = err);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final m = AppScope.of(context);
    // The model's copy: a tap shows at once, before the daemon answers.
    final c = m.contactById(widget.c.linkId) ?? widget.c;
    final current = c.closeness ?? Closeness.normal;
    final busy = m.closenessBusy.contains(c.linkId);
    return Column(key: const Key('closeness'), crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionLabel(l.closenessTitle),
      for (final level in Closeness.all)
        LevelRow(
          key: Key('closeness-$level'),
          name: closenessName(l, level),
          line: closenessLine(l, level),
          selected: current == level,
          busy: busy && current == level,
          danger: level == Closeness.blocked,
          onTap: () => unawaited(_set(level)),
        ),
      if (_error case final e?) ErrorLine(describeError(l, e)),
    ]);
  }
}
