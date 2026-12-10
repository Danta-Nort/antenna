// SPDX-License-Identifier: AGPL-3.0-only
// A phone's PIN (CONTROL §39, D-170): a part of models.dart.

part of 'models.dart';

/// `pin_status`.
final class PinStatusReply extends Reply {
  const PinStatusReply({
    required this.available,
    required this.pin,
    required this.password,
    this.failures = 0,
    this.retryAfterMs,
  });

  factory PinStatusReply.fromJson(Json j) => PinStatusReply(
        available: _bool(j, 'available'),
        pin: _bool(j, 'pin'),
        password: _bool(j, 'password'),
        failures: _optInt(j, 'failures') ?? 0,
        retryAfterMs: _optInt(j, 'retry_after_ms'),
      );

  /// This node can have a PIN: a phone whose app gave the core its device secret. Never on a computer.
  final bool available;

  /// A PIN opens this node.
  final bool pin;

  /// A password added in a slot of its own opens it too.
  final bool password;

  /// Wrong PINs in a row.
  final int failures;

  /// The next PIN is taken only after this many ms.
  final int? retryAfterMs;
}
