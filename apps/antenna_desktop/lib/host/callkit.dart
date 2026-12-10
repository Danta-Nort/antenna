// SPDX-License-Identifier: AGPL-3.0-only
// The iPhone's call screen (CallKit) for calls (D-157, C3) over the `antenna/calls` channel of
// ios/Runner/AntennaCalls.swift: the system rings, answers and ends, and hands the audio session to WebRTC. A call's id
// (32 hex) is its CallKit UUID on the Swift side.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../state/calls.dart';

/// CallKit on iOS; `null` elsewhere.
CallSystem? platformCallSystem() =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS ? ChannelCallKit() : null;

class ChannelCallKit implements CallSystem {
  ChannelCallKit([MethodChannel? channel]) : _ch = channel ?? const MethodChannel('antenna/calls');

  final MethodChannel _ch;

  @override
  void listen({
    required void Function(String id) onAnswer,
    required void Function(String id) onEnd,
    required void Function(String id, bool muted) onMute,
    required void Function() onReset,
  }) {
    _ch.setMethodCallHandler((call) async {
      final args = call.arguments is Map ? Map<String, Object?>.from(call.arguments as Map) : const <String, Object?>{};
      final id = args['id'] as String? ?? '';
      switch (call.method) {
        case 'answer':
          onAnswer(id);
        case 'end':
          onEnd(id);
        case 'mute':
          onMute(id, args['muted'] == true);
        case 'reset':
          onReset();
      }
      return null;
    });
  }

  @override
  Future<bool> incoming(String id, String name, {required bool video}) async {
    try {
      await _ch.invokeMethod<void>('incoming', {'id': id, 'name': name, 'video': video});
      return true;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> outgoing(String id, String name, {required bool video}) =>
      _ch.invokeMethod<void>('outgoing', {'id': id, 'name': name, 'video': video});

  @override
  Future<void> connected(String id) => _ch.invokeMethod<void>('connected', {'id': id});

  @override
  Future<bool> answer(String id) async {
    try {
      await _ch.invokeMethod<void>('answer', {'id': id});
      return true;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> end(String id) => _ch.invokeMethod<void>('end', {'id': id});

  @override
  Future<void> ended(String id, String reason) => _ch.invokeMethod<void>('ended', {'id': id, 'reason': reason});

  @override
  Future<void> muted(String id, bool muted) => _ch.invokeMethod<void>('muted', {'id': id, 'muted': muted});

  @override
  Future<void> ringback(String id, {required bool on}) => _ch.invokeMethod<void>('ringback', {'id': id, 'on': on});

  @override
  Future<void> screen({required bool keepOn, required bool proximity}) =>
      _ch.invokeMethod<void>('screen', {'keepOn': keepOn, 'proximity': proximity});

  @override
  Future<Map<String, String>> facts() async {
    final m = await _ch.invokeMethod<Map<Object?, Object?>>('facts');
    return {
      for (final MapEntry(:key, :value) in (m ?? const <Object?, Object?>{}).entries)
        if (key is String && value is String) key: value,
    };
  }
}
