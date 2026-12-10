// SPDX-License-Identifier: AGPL-3.0-only
// Photos, videos and files shared from other apps on the iPhone (T-35): Share → Antenna. The share extension
// (ios/AntennaShare) only copies what was shared into the app group's share inbox and opens the app
// (`antenna://share`): it never opens the node, never runs the core and never asks where it goes, so it stays far
// below an extension's memory limit and holds no lock of the core's folder when iOS suspends it (the 0xdead10cc lessons
// of T-14 and T-32). The app takes the files over here, over `antenna/share` (ios/Runner/AntennaShareInbox.swift):
// each one moves into the outgoing folder (OutgoingStaging: the same container, one rename), the inbox entry is
// deleted, and the files go where every share goes on the phone: the chat list as "Send to…", then that chat's send
// review (T-29), whose Send or ✕ deletes the copies (a chat never picked deletes them too: PhoneHome._sendShared).
//
// The app asks for them when it starts, when the extension opens it (`sharedAvailable`) and whenever it comes back to
// the front: an extension that could not open the app leaves them for the next time the person opens it.

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../host/outgoing_staging.dart';
import 'android_phone.dart' show SharedFile;

final class IosShareInbox extends ChangeNotifier with WidgetsBindingObserver {
  IosShareInbox({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('antenna/share');

  /// The running app's instance (`null` on Android and in the window).
  static IosShareInbox? instance;

  final MethodChannel _channel;
  final List<SharedFile> _shared = [];
  bool _attached = false;
  Future<void>? _pulling;

  Future<void> attach() async {
    if (_attached) return;
    _attached = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'sharedAvailable') await pull();
      return null;
    });
    WidgetsBinding.instance.addObserver(this);
    await pull();
  }

  @override
  void dispose() {
    if (_attached) {
      _channel.setMethodCallHandler(null);
      WidgetsBinding.instance.removeObserver(this);
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(pull());
  }

  /// The files shared since the last call, in the order they were shared.
  List<SharedFile> takeShared() {
    final out = List<SharedFile>.of(_shared);
    _shared.clear();
    return out;
  }

  /// Takes over what waits in the inbox (one pull at a time; a call during one waits for it).
  Future<void> pull() => _pulling ??= _pull().whenComplete(() => _pulling = null);

  Future<void> _pull() async {
    final Map<String, Object?>? reply;
    try {
      reply = await _channel.invokeMapMethod<String, Object?>('take');
    } on MissingPluginException {
      return;
    } on PlatformException catch (e) {
      debugPrint('antenna/share: ${e.code}');
      return;
    }
    final root = reply?['root'];
    final items = reply?['items'];
    if (root is! String || root.isEmpty || items is! List) return;
    final staging = OutgoingStaging.instance;
    final shares = <String>{};
    var added = 0;
    for (final i in items) {
      if (i is! Map) continue;
      final path = i['path'], name = i['name'], share = i['share'];
      if (path is! String || share is! String || !_inside(share, root) || !path.startsWith('$share/')) continue;
      shares.add(share);
      final moved = staging?.adopt(path, name: name is String ? name : null);
      if (moved == null) continue;
      _shared.add(SharedFile(moved, moved.split('/').last));
      added++;
    }
    // The inbox keeps nothing it handed over: a file that could not be moved is lost here rather than offered again
    // and again
    for (final s in shares) {
      try {
        Directory(s).deleteSync(recursive: true);
      } on FileSystemException catch (e) {
        debugPrint('antenna/share: inbox entry not deleted: ${e.osError?.errorCode}');
      }
    }
    if (added > 0) notifyListeners();
  }

  /// [share] is one entry directly inside the inbox [root]: the only folders this side deletes.
  static bool _inside(String share, String root) {
    final r = root.endsWith('/') ? root.substring(0, root.length - 1) : root;
    if (!share.startsWith('$r/')) return false;
    final rest = share.substring(r.length + 1);
    return rest.isNotEmpty && !rest.contains('/') && rest != '.' && rest != '..';
  }
}
