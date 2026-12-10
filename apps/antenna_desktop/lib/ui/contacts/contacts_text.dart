// SPDX-License-Identifier: AGPL-3.0-only
// The words of the contacts screens (D-171) for what can go wrong: a username's rules and the directory's answers, in
// plain language, never the protocol's codes alone.

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/app_localizations.dart';
import '../../protocol/x_control.dart';
import '../../state/contact_requests.dart';
import '../../state/format.dart';
import '../../state/messages.dart';
import '../../state/username.dart';
import '../app.dart' show AppearanceScope;
import '../app_scope.dart';

/// A username field already shows `@` in front of the name: an `@` typed or pasted at the start (people copy names
/// with it) is dropped, so the field never reads "@@leo_park".
final usernameAtFormatter = TextInputFormatter.withFunction((old, v) {
  final text = v.text.replaceFirst(RegExp(r'^\s*@+'), '');
  if (text == v.text) return v;
  final cut = v.text.length - text.length;
  return TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: (v.selection.extentOffset - cut).clamp(0, text.length)),
  );
});

/// What is wrong with a typed username, as the field says it.
String usernameProblemText(AppLocalizations l, UsernameProblem p) => switch (p) {
      UsernameProblem.empty => l.usernameRules,
      UsernameProblem.tooShort => l.usernameTooShort(usernameMin),
      UsernameProblem.tooLong => l.usernameTooLong(usernameMax),
      UsernameProblem.badCharacter => l.usernameBadCharacter,
      UsernameProblem.badStart => l.usernameBadStart,
      UsernameProblem.badEnd => l.usernameBadEnd,
      UsernameProblem.doubleUnderscore => l.usernameDoubleUnderscore,
      UsernameProblem.reserved => l.usernameReserved,
    };

/// A contacts command's error in words. [name]: the `@name` it was about, for "not found" and "taken".
String describeContactsError(AppLocalizations l, Object e, {String? name}) => switch (e) {
      XControlException(code: ContactsErrorCode.nameTaken) => l.usernameTaken(name ?? ''),
      XControlException(code: ContactsErrorCode.nameHeld) => l.usernameHeld,
      XControlException(code: ContactsErrorCode.nameInvalid) => l.usernameInvalid,
      XControlException(code: ContactsErrorCode.nameUnknown) when name != null => l.addContactNoSuchName(name),
      XControlException(code: ContactsErrorCode.directoryUnreachable) => l.contactsDirectoryUnreachable,
      XControlException(code: ContactsErrorCode.directoryNotServed) => l.contactsDirectoryNotServed,
      XControlException(code: XErrorCode.rateLimited) => l.contactsTooManyTries,
      XControlException(code: XErrorCode.unknownCommand) => l.contactsNeedNewer,
      XControlException(code: ContactsErrorCode.notAccepted) => l.contactsNotAccepted,
      _ => describeError(l, e),
    };

/// "Held until 14 December" for a removed or hidden name.
String usernameHeldLine(AppLocalizations l, int ms) =>
    l.usernameHeldUntil(formatDate(l, DateTime.fromMillisecondsSinceEpoch(ms)));

/// The name the other side sees in a request this node sends (`join.name`, `contact_add.name`): the owner's own name
/// from Settings → Username, or else the username as typed; `null` when there is neither.
String? requestName(BuildContext context) {
  final own = AppearanceScope.read(context)?.profileName?.trim();
  if (own != null && own.isNotEmpty) return own;
  return AppScope.read(context).username?.name;
}
