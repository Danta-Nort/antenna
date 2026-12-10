// SPDX-License-Identifier: AGPL-3.0-only
// A contact's name on screen (D-185, CONTROL §44): the owner's own name for it, else the name it gives itself, else its
// @name, else "New contact" (lib/state/contact_names.dart). Never the daemon's placeholder label.

import '../../l10n/l10n.dart';
import '../../protocol/x_control.dart';
import '../../state/contact_names.dart';

/// What the person sees as [c]'s name.
String contactName(AppLocalizations l, ContactInfo c) => shownContactName(c) ?? l.contactNewName;
