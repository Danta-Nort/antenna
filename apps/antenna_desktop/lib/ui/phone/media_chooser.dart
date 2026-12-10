// SPDX-License-Identifier: AGPL-3.0-only
// The composer's attach button on the phone: the system's photo picker instead of a file dialog, for one photo or
// video in original quality (D-159). A phone checks only pictures, photos and videos (D-158, D-159: no check worker can
// start there), so a picker of any file would offer what cannot be sent.
//
// "+" must work every time (the owner, 2026-12-01: after a screenshot it did nothing). A pick is one at a time here (a
// second tap while one is open joins it instead of asking iOS for a second picker), a picker error ends the pick as
// "nothing picked" rather than an unhandled exception, and a pick that never answers is let go after [pickTimeout], so
// "+" is never held by a call that will not come back. The iOS side ends a pick whose picker is no longer on screen
// when the next one starts (AntennaPlatform.swift, `pickMedia`).
//
// Photos in a chat are picked many at once (T-22: a person had to reopen the picker for every photo): [pickMany] asks
// the system's picker for several (`pickMediaMany`, as a group's photos, D-172) under the same guard, and an app built
// before it picks one.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../host/phone_platform.dart';
import '../files/file_actions.dart';
import '../groups/media_many.dart' show ChannelMediaManyPicker;

/// [FileChooser] for the phone app: one photo or video from the system's picker, the original file.
final class PhoneMediaChooser implements FileChooser {
  PhoneMediaChooser(this.platform, {this.many});

  /// The app's chooser: [platform]'s one-photo picker and the system's picker for several (`pickMediaMany`).
  PhoneMediaChooser.system(PhonePlatform platform) : this(platform, many: const ChannelMediaManyPicker().pickMany);

  final PhonePlatform platform;

  /// The picker for several photos and videos; `null` picks one at a time.
  final Future<List<String>> Function()? many;

  /// How long a pick may stay unanswered before "+" is free again (a person choosing takes far less).
  @visibleForTesting
  static Duration pickTimeout = const Duration(minutes: 10);

  /// The pick under way, which a second tap joins.
  Future<String?>? _pending;

  /// The pick of several under way, which a second tap joins.
  Future<List<String>>? _pendingMany;

  @override
  Future<String?> pick(String confirm) {
    final running = _pending;
    if (running != null) return running;
    final f = _pick().whenComplete(() => _pending = null);
    _pending = f;
    return f;
  }

  Future<String?> _pick() async {
    try {
      return await platform.pickMedia().timeout(pickTimeout, onTimeout: () {
        debugPrint('attach: the photo picker did not answer; "+" is free again');
        return null;
      });
    } on PlatformException catch (e) {
      debugPrint('attach: the photo picker failed: ${e.code}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Several photos and videos from the system's picker, in the order picked; empty when nothing was picked, the
  /// picker failed or did not answer. Without a picker for several (an app built before `pickMediaMany`), one.
  Future<List<String>> pickMany(String confirm) {
    final running = _pendingMany;
    if (running != null) return running;
    final f = _pickMany(confirm).whenComplete(() => _pendingMany = null);
    _pendingMany = f;
    return f;
  }

  Future<List<String>> _pickMany(String confirm) async {
    final several = many;
    if (several != null) {
      try {
        return await several().timeout(pickTimeout, onTimeout: () {
          debugPrint('attach: the photo picker did not answer; "+" is free again');
          return const <String>[];
        });
      } on MissingPluginException {
        // An app built before `pickMediaMany`: one at a time
      } on PlatformException catch (e) {
        if (e.code != 'notImplemented') {
          debugPrint('attach: the photo picker failed: ${e.code}');
          return const [];
        }
      }
    }
    final one = await pick(confirm);
    return one == null ? const [] : [one];
  }
}
