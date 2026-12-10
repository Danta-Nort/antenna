// SPDX-License-Identifier: AGPL-3.0-only
// A call's part outside the app on Android (calls on Android, D-157 amended 2026-12-06) over the `antenna/calls`
// channel of android/…/AntennaCalls.kt. Android has no CallKit: the app's own ring and call screens are the call's
// screens there, as on a computer, and this adds what keeps a call reachable and alive outside them:
// - an incoming call rings with the phone's ringtone (or vibrates, as the ringer is set); while the app is not in front
//   a call notification leads to its ring screen, over the lock screen too, with Accept and Decline;
// - from the start of a call to its end a foreground service holds the microphone (and the camera for video), with an
//   ongoing call notification and End, so the call goes on with the screen off;
// - the ringback of an outgoing call, and the proximity sensor at the ear;
// - a group call's ongoing notification and service too (GroupCallSystem), its End leaving the group call;
// - the phone's facts for a failed call's report (build, Android version, make and model, network kind).
// [incoming] answers `false` (the app's ring screen shows: the notification only leads to it), and [answer] `false`
// (the app answers itself). The texts come from the app's localizations, in the person's language.

import 'dart:async';

import 'package:flutter/services.dart';

import '../l10n/app_localizations.dart';
import '../state/calls.dart';
import '../state/group_call.dart';

final class AndroidCallSystem implements CallSystem, GroupCallSystem {
  AndroidCallSystem(this.strings, {MethodChannel? channel}) : _ch = channel ?? const MethodChannel('antenna/calls') {
    instance = this;
  }

  /// The running app's instance (`null` on iOS, in the window, and on Android without calls).
  static AndroidCallSystem? instance;

  /// How long a call found by a background read rings at most: the core calls a ring older than a minute missed, and
  /// a locked node hears no end (CALL_RING_FRESH_MS in calls/ring.rs).
  static const backgroundRingMs = 60000;

  /// The app's strings in the person's language now.
  final AppLocalizations Function() strings;
  final MethodChannel _ch;

  /// The calls this side knows by id: their contact's name and whether they are video calls, for the notifications.
  final Map<String, ({String name, bool video})> _calls = {};

  /// The calls whose ongoing notification (and service) runs.
  final Set<String> _ongoing = {};

  /// A call answered on the notification of a background ring, before the app was unlocked and knew it: answered as
  /// soon as it rings in the app.
  String? _answerWhenSeen;

  /// A call declined on the notification of a background ring before the app knew it: declined to the caller as soon
  /// as it rings in the app, instead of ringing again after the unlock.
  String? _endWhenSeen;

  void Function(String id)? _onEnd;

  /// The group call this device is in (its ongoing notification), and what the notification's End does to it.
  String? _groupCall;
  void Function(String callId)? _onGroupEnd;

  void Function(String id)? _onAnswer;

  @override
  void listen({
    required void Function(String id) onAnswer,
    required void Function(String id) onEnd,
    required void Function(String id, bool muted) onMute,
    required void Function() onReset,
  }) {
    _onAnswer = onAnswer;
    _onEnd = onEnd;
    _ch.setMethodCallHandler((call) async {
      final args = call.arguments is Map ? Map<String, Object?>.from(call.arguments as Map) : const <String, Object?>{};
      final id = args['id'] as String? ?? '';
      switch (call.method) {
        case 'answer':
          // Before the app knows the call (a background ring, the node still locked) it is answered when it rings
          if (!_calls.containsKey(id)) _answerWhenSeen = id;
          onAnswer(id);
        case 'end' when id.isNotEmpty && id == _groupCall:
          // The group call's End: it is no 1:1 call to decline later
          _groupCall = null;
          _onGroupEnd?.call(id);
        case 'end':
          // Before the app knows the call it is declined when it rings; a pending answer of it goes
          if (!_calls.containsKey(id)) _endWhenSeen = id;
          if (_answerWhenSeen == id) _answerWhenSeen = null;
          _forget(id);
          onEnd(id);
      }
      return null;
    });
  }

  @override
  Future<bool> incoming(String id, String name, {required bool video}) async {
    _calls[id] = (name: name, video: video);
    if (_endWhenSeen == id) {
      // Decline was tapped on the background ring's notification: the call ends now that the app has it, silently
      _endWhenSeen = null;
      await _invoke('stopRinging', {'id': id});
      final end = _onEnd;
      if (end != null) scheduleMicrotask(() => end(id));
      return false;
    }
    if (_answerWhenSeen == id) {
      // Accept was tapped on the background ring's notification: the call is answered now that the app has it
      _answerWhenSeen = null;
      await _invoke('stopRinging', {'id': id});
      final answer = _onAnswer;
      if (answer != null) scheduleMicrotask(() => answer(id));
      return false;
    }
    await _ring(id, name, video: video);
    return false;
  }

  /// A call a background read found ringing (the core's `call` notice, the node locked): the ringtone and the call
  /// notification for at most [backgroundRingMs]; the app is not told until it is unlocked and reads the call itself.
  Future<void> ringFromBackground(String id, String name, {required bool video}) =>
      _ring(id, name, video: video, timeoutMs: backgroundRingMs);

  Future<void> _ring(String id, String name, {required bool video, int? timeoutMs}) {
    final l = strings();
    return _invoke('incoming', {
      'id': id,
      'name': name,
      'video': video,
      'title': video ? l.callIncomingVideo : l.callIncomingVoice,
      'accept': l.callAccept,
      'decline': l.callDecline,
      'channel': l.navCalls,
      'timeoutMs': ?timeoutMs,
    });
  }

  @override
  Future<void> outgoing(String id, String name, {required bool video}) async {
    _calls[id] = (name: name, video: video);
    await _ongoingFor(id);
  }

  @override
  Future<void> connected(String id) => _ongoingFor(id);

  @override
  Future<bool> answer(String id) async {
    await _invoke('stopRinging', {'id': id});
    return false;
  }

  @override
  Future<void> end(String id) async {
    _forget(id);
    await _invoke('end', {'id': id});
  }

  @override
  Future<void> ended(String id, String reason) => end(id);

  @override
  Future<void> muted(String id, bool muted) async {}

  @override
  Future<void> ringback(String id, {required bool on}) => _invoke('ringback', {'id': id, 'on': on});

  @override
  Future<void> screen({required bool keepOn, required bool proximity}) =>
      _invoke('screen', {'keepOn': keepOn, 'proximity': proximity});

  /// The phone's build, Android version, make and model and network kind for a failed call's report (CallFacts.kt);
  /// nothing when the Android side cannot say.
  @override
  Future<Map<String, String>> facts() async {
    try {
      final m = await _ch.invokeMethod<Map<Object?, Object?>>('facts');
      return {
        for (final MapEntry(:key, :value) in (m ?? const <Object?, Object?>{}).entries)
          if (key is String && value is String) key: value,
      };
    } on PlatformException {
      return const {};
    } on MissingPluginException {
      return const {};
    }
  }

  @override
  void listenGroupCall(void Function(String callId) onEnd) => _onGroupEnd = onEnd;

  @override
  Future<void> groupCallOngoing(String callId, String groupName, {required bool video}) {
    _groupCall = callId;
    final l = strings();
    return _invoke('ongoing', {
      'id': callId,
      'name': groupName,
      'video': video,
      'title': video ? l.callIncomingVideo : l.callIncomingVoice,
      'end': l.callEnd,
      'channel': l.navCalls,
    });
  }

  @override
  Future<void> groupCallEnded(String callId) {
    if (_groupCall == callId) _groupCall = null;
    return _invoke('end', {'id': callId});
  }

  Future<void> _ongoingFor(String id) async {
    final c = _calls[id];
    if (c == null || !_ongoing.add(id)) return;
    final l = strings();
    await _invoke('ongoing', {
      'id': id,
      'name': c.name,
      'video': c.video,
      'title': c.video ? l.callIncomingVideo : l.callIncomingVoice,
      'end': l.callEnd,
      'channel': l.navCalls,
    });
  }

  void _forget(String id) {
    _calls.remove(id);
    _ongoing.remove(id);
  }

  Future<void> _invoke(String method, Object? args) async {
    try {
      await _ch.invokeMethod<void>(method, args);
    } on PlatformException {
      // The call goes on in the app's own screens
    } on MissingPluginException {
      // No Android side (a test)
    }
  }
}
