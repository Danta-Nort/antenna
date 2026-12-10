// SPDX-License-Identifier: AGPL-3.0-only
// Offline mailboxes (x-control/7, CONTROL §36, D-144; experimental): a part of requests.dart. Owner commands only: an
// agent connection has none of them. Sent only to a daemon whose `hello_ok.proto` is x-control/7 or newer; an older
// one answers `unknown_command`.

part of 'requests.dart';

/// Turn the mailbox on (the owner password, or an owner proof with [password] empty) or off (an owner session only).
/// [servers] and [trusted] replace the stored lists when given; absent, the stored ones stay.
final class MailboxSetRequest extends XRequest {
  const MailboxSetRequest({required this.enabled, this.servers, this.trusted, this.password});
  final bool enabled;
  final List<String>? servers;
  final List<String>? trusted;
  final String? password;
  @override
  String get cmd => 'mailbox_set';
  @override
  Json get fields => {'enabled': enabled, 'servers': ?servers, 'trusted': ?trusted, 'password': ?password};
}

/// The mailbox settings and the state per contact.
final class MailboxStatusRequest extends XRequest {
  const MailboxStatusRequest();
  @override
  String get cmd => 'mailbox_status';
  @override
  Json get fields => const {};
}

/// Register this device for wakes (x-control/8, CONTROL §38, D-163): the daemon asks the gateway for a push with a code
/// to [token]. The same registration again changes nothing. [gateway] other than the node's own server needs [password].
final class PushRegisterRequest extends XRequest {
  const PushRegisterRequest(
      {required this.platform,
      required this.token,
      required this.app,
      this.keys,
      this.voip,
      this.gateway,
      this.password});
  final String platform;
  final String token;
  final String app;

  /// The app's Web Push keys: required for `up` (UnifiedPush), absent for the others (an addition within x-control/8,
  /// D-169).
  final PushKeys? keys;

  /// The iPhone's PushKit VoIP token, hex (an addition within x-control/8, D-209): a call from a contact who may ring
  /// this phone wakes it with a VoIP push. A core before it refuses the unknown field, so it is sent only when there
  /// is one.
  final String? voip;
  final String? gateway;
  final String? password;
  @override
  String get cmd => 'push_register';
  @override
  Json get fields => {
        'platform': platform,
        'token': token,
        'app': app,
        'keys': ?keys?.toJson(),
        'voip': ?voip,
        'gateway': ?gateway,
        'password': ?password,
      };
}

/// The Web Push keys of a UnifiedPush registration (D-169): the app's P-256 public key, uncompressed (65 bytes), and
/// its authentication secret (16 bytes), each base64url without padding. The gateway encrypts every push for them
/// (RFC 8291).
final class PushKeys {
  const PushKeys({required this.p256dh, required this.auth});
  final String p256dh;
  final String auth;
  Json toJson() => {'p256dh': p256dh, 'auth': auth};

  // The authentication secret is the app's: never printed
  @override
  String toString() => 'PushKeys(<redacted>)';
}

/// The code the verification push carried (x-control/8): handles go on the mailboxes.
final class PushCodeRequest extends XRequest {
  const PushCodeRequest(this.code);
  final String code;
  @override
  String get cmd => 'push_code';
  @override
  Json get fields => {'code': code};
}

/// No more wakes (x-control/8): the targets are removed, the token forgotten.
final class PushOffRequest extends XRequest {
  const PushOffRequest();
  @override
  String get cmd => 'push_off';
  @override
  Json get fields => const {};
}

/// Read every mailbox now (x-control/8): when the app is opened or a notification woke it.
final class MailboxFetchRequest extends XRequest {
  const MailboxFetchRequest({this.timeoutMs});
  final int? timeoutMs;
  @override
  String get cmd => 'mailbox_fetch';
  @override
  Json get fields => {'timeout_ms': ?timeoutMs};
}
