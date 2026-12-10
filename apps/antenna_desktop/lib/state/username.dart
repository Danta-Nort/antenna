// SPDX-License-Identifier: AGPL-3.0-only
// Usernames as people type them (CONTACTS §7.1): the same rules as `antenna_proto::directory::normalize_name`, checked
// while typing so the field can say what is wrong before anything leaves the device. The directory is the authority
// (it also answers "taken" and "held"); this copy only spares a round trip. Only ASCII is lower-cased, as there: Unicode
// case mapping would turn look-alikes into a real name (the Kelvin sign U+212A lower-cases to `k`).

/// A name has at least this many characters (without the `@`).
const usernameMin = 5;

/// At most this many.
const usernameMax = 32;

/// Names nobody may take (`antenna_proto::directory::RESERVED`); every name that contains `antenna` is reserved too.
const reservedUsernames = {
  'abuse', 'account', 'accounts', 'admin', 'administrator', 'admins', 'agent', 'agents', 'anonymous', 'antenna', 'api',
  'billing', 'bot', 'bots', 'ceo', 'contact', 'contacts', 'customer_service', 'customer_support', 'daemon', 'developer',
  'developers', 'directory', 'everyone', 'founder', 'help', 'helpdesk', 'hostmaster', 'info', 'legal', 'mailer_daemon',
  'mailbox', 'moderator', 'moderators', 'news', 'no_reply', 'nobody', 'noreply', 'notifications', 'null', 'official',
  'operator', 'owner', 'payment', 'payments', 'postmaster', 'privacy', 'relay', 'report', 'reports', 'root', 'safety',
  'security', 'server', 'service', 'settings', 'staff', 'status', 'support', 'sysadmin', 'system', 'team', 'terms',
  'trust', 'undefined', 'unknown', 'update', 'updates', 'username', 'verification', 'verified', 'verify', 'webmaster',
};

/// Why a typed name cannot be a username.
enum UsernameProblem { empty, tooShort, tooLong, badCharacter, badStart, badEnd, doubleUnderscore, reserved }

/// The name without its leading `@` and surrounding spaces, as typed (case kept: it is shown that way).
String usernameAsTyped(String input) {
  final t = input.trim();
  return t.startsWith('@') ? t.substring(1) : t;
}

/// The canonical form (lower-case), or `null` when [usernameProblem] finds something.
String? normalizeUsername(String input) => usernameProblem(input) == null ? usernameAsTyped(input).toLowerCase() : null;

/// What is wrong with [input] as a username, in the order the directory checks it; `null` when it is acceptable.
UsernameProblem? usernameProblem(String input) {
  final typed = usernameAsTyped(input);
  if (typed.isEmpty) return UsernameProblem.empty;
  if (typed.codeUnits.any((c) => c > 0x7f)) return UsernameProblem.badCharacter;
  final name = typed.toLowerCase();
  if (name.length < usernameMin) return UsernameProblem.tooShort;
  if (name.length > usernameMax) return UsernameProblem.tooLong;
  if (!RegExp(r'^[a-z0-9_]+$').hasMatch(name)) return UsernameProblem.badCharacter;
  if (!RegExp('^[a-z]').hasMatch(name)) return UsernameProblem.badStart;
  if (name.endsWith('_')) return UsernameProblem.badEnd;
  if (name.contains('__')) return UsernameProblem.doubleUnderscore;
  if (reservedUsernames.contains(name) || name.contains('antenna')) return UsernameProblem.reserved;
  return null;
}
