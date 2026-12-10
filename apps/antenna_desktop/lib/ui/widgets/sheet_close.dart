// SPDX-License-Identifier: AGPL-3.0-only
// How a phone sheet closes, the same everywhere (the owner, 2026-12-01: every screen has its way back): a tall sheet
// has ✕ at the top right, a menu sheet ends with Cancel, as iOS's action sheets do; a sheet whose choices apply at
// once (the picture) has Done at the top right instead.

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../theme/x_theme.dart';

/// ✕ at the top right of a sheet.
class SheetCloseButton extends StatelessWidget {
  const SheetCloseButton({super.key});

  @override
  Widget build(BuildContext context) => IconButton(
        key: const Key('sheet-close'),
        tooltip: context.l.commonClose,
        onPressed: () => Navigator.of(context).maybePop(),
        icon: Icon(Icons.close_rounded, color: XColors.textDim),
      );
}

/// The last row of a menu sheet.
class SheetCancelTile extends StatelessWidget {
  const SheetCancelTile({super.key});

  @override
  Widget build(BuildContext context) => ListTile(
        key: const Key('sheet-cancel'),
        title: Text(context.l.commonCancel,
            textAlign: TextAlign.center, style: XText.title.copyWith(color: XColors.accent)),
        onTap: () => Navigator.of(context).maybePop(),
      );
}
