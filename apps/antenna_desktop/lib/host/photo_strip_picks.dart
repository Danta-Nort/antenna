// SPDX-License-Identifier: AGPL-3.0-only
// What the recent photos in "+" picked (D-219), from the iPhone's `antenna/photo_strip` channel (PhotoStrip.swift): at
// the tap `picking {view}`, so the sheet closes at once, then `picked {view, paths}` once the item is copied (the
// original without its location; an empty list when it could not be). The sheet may be gone by then, so a pick is
// kept here by its platform view's id, not in the widget.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

final class PhotoStripPicks {
  PhotoStripPicks._();

  static final instance = PhotoStripPicks._();

  static const _channel = MethodChannel('antenna/photo_strip');

  /// How long a tapped item may take to arrive (a long video copies for a while; a person waits far less).
  @visibleForTesting
  static Duration timeout = const Duration(minutes: 10);

  final _listeners = <int, void Function(Future<List<String>>)>{};
  final _pending = <int, Completer<List<String>>>{};
  bool _attached = false;

  /// [onPicking] hears the pick of the strip shown as platform view [view]: the paths to come.
  void listen(int view, void Function(Future<List<String>> paths) onPicking) {
    if (!_attached) {
      _attached = true;
      _channel.setMethodCallHandler(handle);
    }
    _listeners[view] = onPicking;
  }

  /// The strip [view] is gone; a pick it started still completes.
  void forget(int view) => _listeners.remove(view);

  /// A call from the iPhone's side.
  @visibleForTesting
  Future<void> handle(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) return;
    final view = args['view'];
    if (view is! int) return;
    switch (call.method) {
      case 'picking':
        final done = _pending.putIfAbsent(view, Completer<List<String>>.new);
        _listeners[view]?.call(done.future.timeout(timeout, onTimeout: () {
          _pending.remove(view);
          debugPrint('photo strip: the picked item did not arrive');
          return const <String>[];
        }));
      case 'picked':
        final paths = [for (final p in (args['paths'] as List<Object?>?) ?? const []) if (p is String) p];
        final done = _pending.remove(view);
        if (done == null || done.isCompleted) return;
        done.complete(paths);
    }
  }
}
