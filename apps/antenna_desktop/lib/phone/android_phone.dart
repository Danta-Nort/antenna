// SPDX-License-Identifier: AGPL-3.0-only
// The phone app's Android side (D-142) over the `antenna/android` channel (android/…/AntennaPlatform.kt):
// - staying connected in the background: while the keys are unlocked and the setting is on, a foreground service keeps
//   the app's process, and with it the core's links, running after the screen closes (Android's low-priority
//   "Antenna is connected" notification); on lock or with the setting off it stops;
// - message notifications tied to their chat: a tap opens it, Reply answers in it through the same `send` as the
//   composer (policy and secret scanner included). They say who wrote and what as the iPhone's do (D-164): the
//   contact's name and the message for levels 3 and above, as far as Settings → Notifications show allows;
// - reading the mailboxes while the app is away (D-168): Android's WorkManager asks for a read (`backgroundRead`),
//   after a UnifiedPush wake or on its 15-minute schedule. An unlocked core reads at once; a locked one (the process
//   was started for this) runs the core's extension path with the phone's device key, and its notices become
//   notifications;
// - files shared from other apps (Share → Antenna): the person picks the chat, the files wait in its composer;
// - the notification permission, asked once after the first unlock.
// The strings come from the app's localizations, so Android shows them in the person's language.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../host/notifier.dart';
import '../host/push_host.dart' show NotifyPreview;
import '../l10n/app_localizations.dart';
import '../protocol/x_control.dart' show BackgroundNotice, BackgroundReport;
import '../state/app_model.dart';
import '../state/threads.dart';
import '../ui/message_words.dart';
import 'android_calls.dart';

/// A chat a notification asks to open.
final class ChatTarget {
  const ChatTarget(this.linkId, this.chat);
  final String linkId;
  final ThreadKey chat;
}

/// A file another app shared, copied into the app's cache.
final class SharedFile {
  const SharedFile(this.path, this.name);
  final String path;
  final String name;
}

/// One run of the core's extension path for a locked node ([preview]: the owner's choice as its index); `null` when
/// the core could not run it.
typedef BackgroundRun = Future<BackgroundReport?> Function(int preview);

final class AndroidPhone extends ChangeNotifier implements ChatNotifier {
  AndroidPhone(this.model, this.strings, {MethodChannel? channel, this.locked})
      : _channel = channel ?? const MethodChannel('antenna/android');

  /// Reads a locked node's mailboxes (the phone's device key is known); `null`: a locked node waits for the person.
  final BackgroundRun? locked;

  /// The running app's instance (`null` on iOS and in the window).
  static AndroidPhone? instance;

  final AppModel model;

  /// The app's strings in the person's language now.
  final AppLocalizations Function() strings;
  final MethodChannel _channel;

  /// The setting "Stay connected in the background" (kept by the Android side; on by default).
  bool get stayConnected => _stayConnected;
  bool _stayConnected = true;

  bool _running = false;
  bool _askedNotifications = false;
  final List<SharedFile> _shared = [];
  ChatTarget? _opened;

  Future<void> attach() async {
    _channel.setMethodCallHandler(_onCall);
    try {
      _stayConnected = await _channel.invokeMethod<bool>('stayConnected') ?? true;
    } on PlatformException {
      // Keep the default.
    }
    model.addListener(_sync);
    await _pullShared();
    await _pullOpened();
    _sync();
    final l = strings();
    await _invoke('strings', {'reading': l.androidReadingText, 'channel': l.androidChannelConnection});
    // Reads asked for while the engine started wait for this.
    await _invoke('ready', null);
  }

  bool _reading = false;

  /// One read of the mailboxes while the app is away (D-168); `true` when it ran. An unlocked core reads at once
  /// (its messages then notify as any other); a locked one runs the extension path, whose notices are shown here.
  @visibleForTesting
  Future<bool> backgroundRead() async {
    if (_reading) return false;
    _reading = true;
    try {
      if (model.phase == Phase.unlocked) {
        await model.fetchMailboxNow();
        return true;
      }
      final run = locked;
      if (run == null) return false;
      final report = await run((model.notifyPreview ?? NotifyPreview.content).index);
      if (report == null) return false;
      final l = strings();
      for (final n in report.notices) {
        final title = noticeTitle(l, title: n.title, group: n.group, agent: n.agent, fallback: l.notifyMessageTitle);
        // A call that still rings (the core's `call`, under a minute old) rings as a call: the ringtone and the call
        // notification over the lock screen; Accept opens the app, which answers once it is unlocked and sees the call
        final calls = AndroidCallSystem.instance;
        if (n.kind == 'call' && n.id != null && calls != null) {
          await calls.ringFromBackground(n.id!, title, video: n.video);
          continue;
        }
        await _notify(title, glance(l, n), null, null, thread: n.thread ?? '');
      }
      return report.outcome == 'done';
    } finally {
      _reading = false;
    }
  }

  /// A notice's body: the same words as the chat list's row (message_words.dart), as the iPhone's extension says.
  @visibleForTesting
  static String glance(AppLocalizations l, BackgroundNotice n) =>
      noticeBody(l,
          kind: n.kind, text: n.text, name: n.name, durationMs: n.durationMs, who: n.title, videoNote: n.videoNote);

  Future<Object?> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'reply':
        return reply(call.arguments);
      case 'backgroundRead':
        return backgroundRead();
      case 'sharedAvailable':
        await _pullShared();
      case 'openedAvailable':
        await _pullOpened();
    }
    return null;
  }

  /// A reply typed into a notification ({link, agent, text}): sent to that chat as from its composer. `true` when the
  /// core took it (the chat shows its delivery as usual).
  @visibleForTesting
  Future<bool> reply(Object? args) async {
    if (args is! Map) return false;
    final link = args['link'], agent = args['agent'], text = args['text'];
    if (link is! String || text is! String || text.trim().isEmpty) return false;
    if (model.phase != Phase.unlocked || model.contactById(link) == null) return false;
    await model.select(link, chat: agent is String && agent.isNotEmpty ? ThreadKey.agent(agent) : ThreadKey.person);
    try {
      return await model.send(text) != null;
    } on Exception {
      return false;
    }
  }

  /// Turns staying connected on or off (Settings).
  Future<void> setStayConnected(bool on) async {
    _stayConnected = on;
    notifyListeners();
    await _invoke('setStayConnected', {'on': on});
    _sync();
  }

  /// The chat a tapped notification asked for, once.
  ChatTarget? takeOpened() {
    final t = _opened;
    _opened = null;
    return t;
  }

  /// The files shared from other apps since the last call.
  List<SharedFile> takeShared() {
    final out = List<SharedFile>.of(_shared);
    _shared.clear();
    return out;
  }

  Future<void> _pullShared() async {
    final list = await _invoke('takeShared', null);
    if (list is! List) return;
    for (final f in list) {
      if (f is Map && f['path'] is String && f['name'] is String) {
        _shared.add(SharedFile(f['path']! as String, f['name']! as String));
      }
    }
    if (_shared.isNotEmpty) notifyListeners();
  }

  Future<void> _pullOpened() async {
    final m = await _invoke('takeOpened', null);
    if (m is! Map || m['link'] is! String) return;
    final agent = m['agent'];
    _opened = ChatTarget(m['link']! as String, agent is String && agent.isNotEmpty ? ThreadKey.agent(agent) : ThreadKey.person);
    notifyListeners();
  }

  /// The service runs exactly while the keys are unlocked and the setting is on.
  void _sync() {
    final want = _stayConnected && model.phase == Phase.unlocked;
    if (want == _running) return;
    _running = want;
    final l = strings();
    if (want && !_askedNotifications) {
      _askedNotifications = true;
      unawaited(_invoke('askNotifications', null));
    }
    unawaited(_invoke('background', {
      'on': want,
      'title': l.androidConnectedTitle,
      'text': l.androidConnectedBody,
      'channel': l.androidChannelConnection,
    }));
  }

  @override
  Future<void> show({required String title, required String body}) => _notify(title, body, null, null);

  @override
  Future<void> showChat({required String title, required String body, required String linkId, String? agent}) =>
      _notify(title, body, linkId, agent);

  /// [thread]: a notice of the extension path, grouped by the core's opaque thread (no chat to open or answer).
  Future<void> _notify(String title, String body, String? link, String? agent, {String? thread}) async {
    final l = strings();
    await _invoke('notify', {
      'title': notificationText(title),
      'body': notificationText(body),
      'link': link,
      'agent': agent,
      'thread': ?thread,
      'reply': l.notifyReply,
      'sent': l.notifyReplySent,
      'failed': l.notifyReplyFailed,
      'channel': l.androidChannelMessages,
    });
  }

  Future<Object?> _invoke(String method, Object? args) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  void dispose() {
    model.removeListener(_sync);
    super.dispose();
  }
}
