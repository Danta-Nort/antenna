// SPDX-License-Identifier: AGPL-3.0-only
// A contact's device asks to restore the history it lost (x-control/9 addition, CONTROL §12, D-164 amended
// 2026-12-07): the request on a contact, the `restore` event and the `restore` reply. A part of models.dart. The daemon
// holds everything back until the owner answers; these models only carry what it says. An older daemon sends none.

part of 'models.dart';

/// What a contact's device asks to get back: messages it had confirmed holding and now says it lacks.
final class RestoreRequest {
  const RestoreRequest({required this.count, required this.fromMs, required this.toMs, this.atMs = 0, this.expiresMs = 0});

  /// The request in [j], or `null` when there is none.
  static RestoreRequest? maybe(Object? j) => j is Map<String, Object?>
      ? RestoreRequest(
          count: _optInt(j, 'count') ?? 0,
          fromMs: _optInt(j, 'from_ms') ?? 0,
          toMs: _optInt(j, 'to_ms') ?? 0,
          atMs: _optInt(j, 'at_ms') ?? 0,
          expiresMs: _optInt(j, 'expires_ms') ?? 0,
        )
      : null;

  /// How many messages it would get back.
  final int count;

  /// The oldest and the newest of them, by their authors' time, Unix ms.
  final int fromMs;
  final int toMs;

  /// When the contact first asked, and when the request is dropped unanswered, Unix ms.
  final int atMs;
  final int expiresMs;
}

/// Event `restore` (owner only): a contact's request came, grew, or went ([request] `null`: answered or dropped).
final class RestoreEvent extends XEvent {
  const RestoreEvent({required this.contact, required this.linkId, this.request});
  final String contact;
  final String linkId;
  final RestoreRequest? request;
}

/// Reply `restore`: the owner's answer was taken.
final class RestoreReply extends Reply {
  const RestoreReply({required this.contact, required this.allowed});
  final String contact;
  final bool allowed;
}
