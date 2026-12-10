// SPDX-License-Identifier: AGPL-3.0-only
// Wakes on the phone (D-163, MAILBOX §6.5): the iOS side (ios/Runner/AntennaPush.swift) and the Android side
// (android/…/AntennaPush.kt: UnifiedPush, D-168) over the `antenna/push` channel. The app asks the OS for
// notifications and a device token or endpoint (`register`); it answers later, and so does every push the app is
// handed (the code of a verification push, a tap on "New message"). They wait in the Runner until the Dart side takes
// them (`takePending`, nudged by `pushAvailable`), so nothing is lost while the engine starts.
// The token is passed to the core and kept only there; it is never logged.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// What iOS handed the app.
sealed class PushEvent {
  const PushEvent();
}

/// The device token (hex), the platform (`apns` for TestFlight and App Store builds, `apns-sandbox` for a development
/// build) and the app's bundle id. On Android (`up`, UnifiedPush, D-168) the token is the distributor's endpoint URL,
/// with the Web Push keys of RFC 8291 the gateway encrypts to ([p256dh], [auth], base64url).
final class PushToken extends PushEvent {
  const PushToken({required this.token, required this.platform, required this.app, this.p256dh, this.auth});
  final String token;
  final String platform;
  final String app;
  final String? p256dh;
  final String? auth;
}

/// The code a verification push carried (base64url).
final class PushCode extends PushEvent {
  const PushCode(this.code);
  final String code;
}

/// The iPhone's PushKit VoIP token (hex, D-209): the core seals it into the push handles of the contacts whose call
/// rings here, so their call wakes the phone with a VoIP push and CallKit rings at once.
final class PushVoipToken extends PushEvent {
  const PushVoipToken(this.token);
  final String token;
}

/// A call's VoIP push arrived and CallKit rings it (D-209, ios/Runner/AntennaVoip.swift): the node opens now, in the
/// background, and reads the call's offer from the mailbox; [call] is the call's ID (32 hex) when the Runner's own
/// read already found it.
final class PushCall extends PushEvent {
  const PushCall({this.call});
  final String? call;
}

/// CallKit has no call from this app any more (T-32): a VoIP push's hold on the node ends now, so a pushed call that was
/// declined, missed or ended before the app took it parks the node at once.
final class PushCallGone extends PushEvent {
  const PushCallGone();
}

/// A "New message" push arrived while the app was open, or the person tapped one: read the mailboxes now.
final class PushOpened extends PushEvent {
  const PushOpened({this.thread});

  /// The tapped notification's contact, as the extension grouped it (`threadIdentifier`, a hash of the link, never
  /// its ID): its chat opens ([NotifyThreadHost]). `null` for a push that arrived in the foreground or a generic one.
  final String? thread;
}

/// Which contact a tapped notification's `threadIdentifier` stands for: the extension groups a contact's notifications
/// by a hash of the link (extension.rs `thread_of`), so the Runner hashes the app's links the same way to find it.
abstract interface class NotifyThreadHost {
  /// The link of [links] (hex IDs) whose thread is [thread]; `null` when none is.
  Future<String?> linkOfThread(String thread, List<String> links);
}

/// iOS's push registration, behind an interface so the model is testable without a phone.
abstract interface class PushHost {
  /// Ask for notifications (the system asks the person once) and a device token, which arrives as a [PushToken].
  Future<void> register();

  /// Everything iOS hands the app, in order.
  Stream<PushEvent> get events;
}

/// What a notification may show on the phone (D-164), like Signal's "Show" setting. The Notification Service Extension
/// applies it, and shows nothing of a contact below trust level 3 whatever is chosen (SPEC §13).
enum NotifyPreview {
  /// The contact's name and the message (the default).
  content,

  /// The contact's name only.
  name,

  /// Neither: "New message".
  nothing,
}

/// Where the owner's choice is kept: the app group's defaults, which the extension reads.
abstract interface class NotifyPreviewHost {
  /// The choice; `null` when this build has no extension that could apply it.
  Future<NotifyPreview?> preview();

  Future<void> setPreview(NotifyPreview p);
}

/// Posts a notification the core described (D-164 as amended 2026-12-07): the session of a call on a locked phone reads
/// the messages that come meanwhile, which the Notification Service Extension cannot (the app holds the data folder),
/// and tells their notices; the Runner posts each as the extension would have shown it.
abstract interface class NoticePostHost {
  /// Post [notice]: the fields of the extension's notices (`title`, `kind`, `text`, `thread`, `level`, …).
  Future<void> post(Map<String, Object?> notice);
}

/// The Runner's `antenna/push` channel.
final class ChannelPushHost implements PushHost, NotifyPreviewHost, NotifyThreadHost, NoticePostHost {
  ChannelPushHost() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'pushAvailable') await _pull();
      return null;
    });
    unawaited(_pull());
  }

  static const _channel = MethodChannel('antenna/push');
  final _events = StreamController<PushEvent>.broadcast();

  @override
  Stream<PushEvent> get events => _events.stream;

  @override
  Future<void> register() async {
    try {
      await _channel.invokeMethod<void>('register');
    } on MissingPluginException {
      // A Runner without push (tests, an old build): the phone reads its mailboxes while the app is open.
    } on PlatformException catch (e) {
      debugPrint('antenna/push: register: ${e.code}');
    }
  }

  @override
  Future<NotifyPreview?> preview() async {
    try {
      final v = await _channel.invokeMethod<int>('preview');
      return v == null ? null : NotifyPreview.values[v.clamp(0, NotifyPreview.values.length - 1)];
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> setPreview(NotifyPreview p) async {
    try {
      await _channel.invokeMethod<void>('setPreview', p.index);
    } on MissingPluginException {
      // A Runner without the extension: nothing to keep
    } on PlatformException catch (e) {
      debugPrint('antenna/push: setPreview: ${e.code}');
    }
  }

  @override
  Future<void> post(Map<String, Object?> notice) async {
    try {
      await _channel.invokeMethod<void>('post', notice);
    } on MissingPluginException {
      // A Runner without notifications (tests, an old build): nothing to post
    } on PlatformException catch (e) {
      debugPrint('antenna/push: post: ${e.code}');
    }
  }

  @override
  Future<String?> linkOfThread(String thread, List<String> links) async {
    try {
      return await _channel.invokeMethod<String>('linkOfThread', {'thread': thread, 'links': links});
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      debugPrint('antenna/push: linkOfThread: ${e.code}');
      return null;
    }
  }

  Future<void> _pull() async {
    List<Object?> pending;
    try {
      pending = await _channel.invokeListMethod<Object?>('takePending') ?? const [];
    } on MissingPluginException {
      return;
    } on PlatformException catch (e) {
      debugPrint('antenna/push: ${e.code}');
      return;
    }
    for (final p in pending) {
      if (p is Map) {
        final e = parsePushEvent(p.cast<Object?, Object?>());
        if (e != null) _events.add(e);
      }
    }
  }
}

/// One event of the Runner's queue: `{kind: token|voip|call|callGone|code|opened, …}`; `null` for anything else.
@visibleForTesting
PushEvent? parsePushEvent(Map<Object?, Object?> m) {
  String? s(String k) => m[k] is String ? m[k]! as String : null;
  return switch (s('kind')) {
    'token' when s('token') != null && s('platform') != null && s('app') != null =>
      PushToken(token: s('token')!, platform: s('platform')!, app: s('app')!, p256dh: s('p256dh'), auth: s('auth')),
    'voip' when s('token') != null => PushVoipToken(s('token')!),
    'call' => PushCall(call: s('call')),
    'callGone' => const PushCallGone(),
    'code' when s('code') != null => PushCode(s('code')!),
    'opened' => PushOpened(thread: s('thread')),
    _ => null,
  };
}
