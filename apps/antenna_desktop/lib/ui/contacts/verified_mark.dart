// SPDX-License-Identifier: AGPL-3.0-only
// The verification mark (D-171, CONTACTS §3, §5): a contact found by `@name` or a link starts "Not verified", a quiet
// grey word with an outline shield, never red and never a warning (verification is optional, as in Signal and
// WhatsApp, and Threema shows its level as a colour, not a gate). A verified contact shows a small check. Tapping it
// opens "Verify security code". A contact from a daemon older than x-control/9 shows nothing: its links were all
// verified with the code when they were made.

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../theme/x_theme.dart';
import 'verify_page.dart';

class VerifiedMark extends StatelessWidget {
  const VerifiedMark({super.key, required this.verified, this.scanned = false, this.onTap});

  /// The mark of a contact: `null` when the daemon says nothing of it (older than x-control/9).
  static Widget? of(BuildContext context, ContactInfo c, {bool tappable = true}) {
    if (c.verified == null && c.via == null) return null;
    return VerifiedMark(
      verified: c.isVerified,
      scanned: c.via == ContactVia.qr && c.isVerified,
      onTap: tappable ? () => unawaited(openVerify(context, c.linkId)) : null,
    );
  }

  final bool verified;

  /// Verified because the code was scanned in person.
  final bool scanned;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final l = context.l;
    final color = verified ? XColors.ok : XColors.textMute;
    final text = verified ? (scanned ? l.verifyScannedInPerson : l.verifyVerified) : l.verifyNotVerified;
    final mark = Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(verified ? Icons.verified_rounded : Icons.shield_outlined, size: 14, color: color),
      const SizedBox(width: 4),
      Flexible(
        child: Text(text,
            overflow: TextOverflow.ellipsis, style: XText.label.copyWith(color: verified ? XColors.ok : XColors.textDim)),
      ),
    ]);
    return Tooltip(
      message: verified ? l.verifyVerifiedTooltip : l.verifyNotVerifiedTooltip,
      child: InkWell(
        key: Key(verified ? 'verified-mark-yes' : 'verified-mark-no'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(XRadius.s),
        child: Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: mark),
      ),
    );
  }
}
