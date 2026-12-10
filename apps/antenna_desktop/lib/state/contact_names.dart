// SPDX-License-Identifier: AGPL-3.0-only
// What a contact is called on screen (D-185, CONTROL §44): the owner's own name for the contact when the owner gave
// one; otherwise the name the contact gives itself (its `name` message, PROTOCOL §31.1); otherwise its `@name`; and
// otherwise nothing, which the UI words as "New contact" with a prompt to name them. The daemon's placeholder label
// for a contact nobody named (`contact-<8 hex>`) is an identifier for commands and never shown to a person.

import '../protocol/x_control.dart';

/// The label the daemon gives a contact made without one: `contact-` and the first 8 hex digits of its link ID, with
/// `-<n>` when that was taken.
bool placeholderLabel(String label, String linkId) {
  if (linkId.length < 8) return false;
  final base = 'contact-${linkId.substring(0, 8).toLowerCase()}';
  if (label == base) return true;
  if (!label.startsWith('$base-')) return false;
  final n = label.substring(base.length + 1);
  return n.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(n);
}

/// The owner named the contact (its label is not the daemon's placeholder).
bool ownerNamed(ContactInfo c) => c.label.trim().isNotEmpty && !placeholderLabel(c.label, c.linkId);

/// The name to show for [c]; `null` when nobody has named it yet (the UI says "New contact").
String? shownContactName(ContactInfo c) {
  if (ownerNamed(c)) return c.label;
  final own = c.peerName?.trim();
  if (own != null && own.isNotEmpty) return own;
  final at = c.username ?? c.peerUsername;
  if (at != null && at.isNotEmpty) return '@$at';
  return null;
}
