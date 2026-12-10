// SPDX-License-Identifier: AGPL-3.0-only
// The parts the phone's contact page and group page share, as Signal's profile sheets: the round buttons with their
// labels under the picture, and the rows of the inset cards.

import 'package:flutter/material.dart';

import '../../theme/x_theme.dart';

/// A round glass button with its label under it.
class ProfileRoundButton extends StatelessWidget {
  const ProfileRoundButton(this.id, this.icon, this.label, this.onTap, {super.key});
  final String id;
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: SizedBox(
          width: 72,
          child: InkResponse(
            key: Key(id),
            onTap: onTap,
            radius: 40,
            child: Column(children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(color: XColors.bg1, shape: BoxShape.circle, border: Border.all(color: XColors.line)),
                child: Icon(icon, color: XColors.text),
              ),
              const SizedBox(height: 4),
              Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: XText.meta.copyWith(color: XColors.text)),
            ]),
          ),
        ),
      );
}

/// A card's row: an icon, the label, a value and › on the right.
class ProfileRow extends StatelessWidget {
  const ProfileRow(this.id, this.icon, this.label, this.onTap,
      {super.key, this.value, this.danger = false, this.accent = false});
  final String id;
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final String? value;
  final bool danger;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final color = danger ? XColors.danger : (accent ? XColors.accent : XColors.text);
    return ListTile(
      key: Key(id),
      minTileHeight: 52,
      leading: Icon(icon, color: danger ? XColors.danger : (accent ? XColors.accent : XColors.textDim)),
      title: Text(label, style: XText.body.copyWith(color: color)),
      trailing: danger || accent
          ? null
          : Row(mainAxisSize: MainAxisSize.min, children: [
              if (value != null) Text(value!, style: XText.bodyDim),
              Icon(Icons.chevron_right_rounded, color: XColors.textMute),
            ]),
      onTap: onTap,
    );
  }
}
