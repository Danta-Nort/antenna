// SPDX-License-Identifier: AGPL-3.0-only
// A person's @name under their name on the phone (the contact page, my own profile), as Telegram's and Signal's: a tap
// copies it ("Copied"), a long press opens the system's share sheet with it; when no @name is known yet, a grey
// "@name not set" stands in its place, so the line is never silently missing (the owner, 2026-12-01: "why can't I
// copy her @name?"). There is no web link for an @name to share with it: the @name alone is what others type in
// Add contact.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../host/contact_share.dart';
import '../../l10n/l10n.dart';
import '../../theme/x_theme.dart';

class UsernameLine extends StatelessWidget {
  const UsernameLine(this.username, {super.key});

  /// Without the leading `@`; `null`: none known.
  final String? username;

  Future<void> _copy(BuildContext context, String text) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final copied = context.l.bubbleCopied;
    await Clipboard.setData(ClipboardData(text: text));
    unawaited(HapticFeedback.selectionClick());
    messenger?.showSnackBar(SnackBar(content: Text(copied), duration: const Duration(seconds: 2)));
  }

  Future<void> _share(BuildContext context, String text) async {
    final sharer = TextSharer.instance;
    // No share sheet here (a computer): the @name is copied instead
    if (sharer == null || !await sharer.share(text)) {
      if (context.mounted) await _copy(context, text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final u = username;
    if (u == null || u.isEmpty) {
      return Text(context.l.usernameAtNotSet,
          key: const Key('username-none'), style: XText.body.copyWith(color: XColors.textMute));
    }
    final text = '@$u';
    return Semantics(
      button: true,
      child: InkWell(
        key: const Key('username-line'),
        borderRadius: BorderRadius.circular(XRadius.m),
        onTap: () => unawaited(_copy(context, text)),
        onLongPress: () => unawaited(_share(context, text)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(child: Text(text, style: XText.body.copyWith(color: XColors.accent))),
            const SizedBox(width: 4),
            Icon(Icons.copy_rounded, size: 16, color: XColors.textMute),
          ]),
        ),
      ),
    );
  }
}
