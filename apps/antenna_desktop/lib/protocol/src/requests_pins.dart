// SPDX-License-Identifier: AGPL-3.0-only
// A phone's PIN and an added password (CONTROL §39, D-170, experimental): a part of requests.dart. On a node with a
// PIN, the PIN (4 to 6 digits) goes in the `password` field of any owner command, and the daemon checks it through
// the PIN slot and its count of wrong PINs; a password is at least 8 bytes, so the two never meet.

part of 'requests.dart';

/// How this node opens (no session, any state): whether it can have a PIN (the app gave the core its device secret),
/// has one, has an added password, and the wait after wrong PINs.
final class PinStatusRequest extends XRequest {
  const PinStatusRequest();
  @override
  String get cmd => 'pin_status';
  @override
  Json get fields => const {};
}

/// Set or change the PIN; [password] is the password or the current PIN.
final class PinSetRequest extends XRequest {
  const PinSetRequest({required this.password, required this.pin});
  final String password;
  final String pin;
  @override
  String get cmd => 'pin_set';
  @override
  Json get fields => {'password': password, 'pin': pin};

  @override
  String toString() => 'PinSetRequest(…)';
}

/// Remove the PIN: the node opens with a password only. Refused while the PIN is the only way in.
final class PinRemoveRequest extends XRequest {
  const PinRemoveRequest(this.password);
  final String password;
  @override
  String get cmd => 'pin_remove';
  @override
  Json get fields => {'password': password};

  @override
  String toString() => 'PinRemoveRequest(…)';
}

/// Add a password (or change the one added before); [password] is the password or the PIN.
final class PasswordSetRequest extends XRequest {
  const PasswordSetRequest({required this.password, required this.newPassword});
  final String password;
  final String newPassword;
  @override
  String get cmd => 'password_set';
  @override
  Json get fields => {'password': password, 'new_password': newPassword};

  @override
  String toString() => 'PasswordSetRequest(…)';
}
