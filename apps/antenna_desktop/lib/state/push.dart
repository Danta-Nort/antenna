// SPDX-License-Identifier: AGPL-3.0-only
// Wakes on the phone (x-control/8, CONTROL §38, D-163, MAILBOX §6): once the node is unlocked and its mailbox is on,
// the app asks iOS for a device token (Android: a UnifiedPush endpoint with its Web Push keys, D-168) and hands it to
// the core (`push_register`); the code of the verification push goes to the core too (`push_code`), which then puts a
// handle on each of its mailboxes. A "New message" push carries nothing: when it arrives or is tapped, and whenever
// the app comes to the front, the app asks the core to read its mailboxes at once (`mailbox_fetch`).
// Computers have no [PushHost]: nothing here runs there.
//
// What a notification may show (D-164) is the owner's choice in Settings, kept where the Notification Service
// Extension reads it ([NotifyPreviewHost]); the extension shows nothing of a contact below trust level 3 whatever it
// is.
//
// Calls (D-209): the iPhone also hands its PushKit VoIP token, which goes to the core with the device token, so a call
// from a contact who may ring this phone is a VoIP push that CallKit rings at once (ios/Runner/AntennaVoip.swift). Such
// a push opens the node in the background ([callPushed]), so the call's offer is read from the mailbox while CallKit
// rings, and the answer connects with the screen locked.

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../host/push_host.dart';
import '../protocol/x_control.dart';
import 'mailbox.dart';

mixin PushMixin on ChangeNotifier, MailboxMixin {
  /// iOS's push registration; `null` on a computer.
  PushHost? pushHost;

  StreamSubscription<PushEvent>? _pushSub;
  PushToken? _pushToken;

  /// The PushKit VoIP token (D-209), registered together with [_pushToken].
  String? _voipToken;

  /// A call's VoIP push rang CallKit: open the node in the background now, so the offer arrives ([ParkMixin]).
  Future<void> callPushed(String? call);

  /// CallKit has no call any more: the push's hold on the node ends, and a node open in the background parks (T-32).
  void callsGone();

  /// A code that came before the core could take it (the app was opened by the verification push itself).
  String? _pendingCode;

  /// The token was asked for in this run.
  bool _pushAsked = false;

  /// The core is unlocked with an owner session: it can take the token and the code.
  bool get pushReady;

  /// The contacts are read and the core is open (not parked): a tapped notification's chat can be found and opened.
  bool get openChatReady;

  /// The links' IDs, to find a tapped notification's contact among.
  List<String> get notifyLinks;

  /// The thread of the notification the person tapped, until its chat can be found.
  String? _openedThread;

  /// The chat a tapped notification asked for, found; the phone's home opens it ([takeOpenedChat]).
  String? _openedChat;

  /// The link whose chat a tapped notification asked for, once.
  String? takeOpenedChat() {
    final c = _openedChat;
    _openedChat = null;
    return c;
  }

  /// The tapped notification's contact, as soon as the contacts are read and the core is open: the app opens on that
  /// chat with the message already there (it came in with the core's own open: the extension committed it, or the
  /// spool went in first), before any mailbox is read.
  Future<void> resolveOpenedChat() async {
    final thread = _openedThread;
    final host = pushHost;
    if (thread == null || host is! NotifyThreadHost || !openChatReady) return;
    _openedThread = null;
    final link = await (host as NotifyThreadHost).linkOfThread(thread, notifyLinks);
    if (link == null) return;
    _openedChat = link;
    safeNotify();
  }

  AppLifecycleListener? _resume;

  /// What a notification may show; `null` when this build has no extension to apply it (the Settings row is hidden).
  NotifyPreview? notifyPreview;

  /// Listen to iOS's push events (the phone's start); with [readOnResume], read the mailboxes whenever the app comes
  /// to the front.
  void attachPush(PushHost host, {bool readOnResume = false}) {
    pushHost = host;
    unawaited(_pushSub?.cancel());
    _pushSub = host.events.listen((e) => unawaited(_onPush(e)));
    if (readOnResume) _resume ??= AppLifecycleListener(onResume: () => unawaited(fetchMailboxNow()));
    unawaited(_loadNotifyPreview(host));
  }

  Future<void> _loadNotifyPreview(PushHost host) async {
    if (host is! NotifyPreviewHost) return;
    notifyPreview = await (host as NotifyPreviewHost).preview();
    safeNotify();
  }

  /// A message the session of a call on a locked phone read: the Runner posts its notification, as the extension would
  /// have (D-164 as amended 2026-12-07).
  Future<void> postNotice(Map<String, Object?> notice) async {
    final host = pushHost;
    if (host is! NoticePostHost) return;
    await (host as NoticePostHost).post(notice);
  }

  /// The owner chose what a notification shows.
  Future<void> setNotifyPreview(NotifyPreview p) async {
    final host = pushHost;
    if (host is! NotifyPreviewHost) return;
    notifyPreview = p;
    safeNotify();
    await (host as NotifyPreviewHost).setPreview(p);
  }

  /// After an unlock, or the mailbox turned on: ask iOS for a token, once per run (iOS answers with the same token
  /// unless it changed; the core asks the gateway for nothing then).
  Future<void> pushStart() async {
    final host = pushHost;
    if (host == null || !pushReady || !(mailbox?.enabled ?? false)) return;
    if (_pushToken != null) {
      await _pushRegister();
      return;
    }
    if (_pushAsked) return;
    _pushAsked = true;
    await host.register();
  }

  @override
  Future<void> mailboxChanged({required bool enabled}) => enabled ? pushStart() : pushStop();

  /// The mailbox was turned off on this phone: no more wakes.
  Future<void> pushStop() async {
    if (pushHost == null) return;
    _pushAsked = false;
    try {
      mailbox = await daemon.pushOff();
      safeNotify();
    } on XClientException {
      // An older core, or locked: nothing to remove
    }
  }

  /// Read the mailboxes now: the app came to the front, or a push arrived or was tapped. Quiet on failure: the core's
  /// own long poll reads them anyway.
  Future<void> fetchMailboxNow() async {
    if (pushHost == null || !pushReady || !mailboxSupported || !(mailbox?.enabled ?? false)) return;
    try {
      await daemon.mailboxFetch(timeoutMs: 8000);
    } on XClientException {
      // Locked meanwhile, or a core before mailbox_fetch
    }
  }

  Future<void> _onPush(PushEvent e) async {
    switch (e) {
      case final PushToken t:
        _pushToken = t;
        await _pushRegister();
      case PushVoipToken(:final token):
        if (token == _voipToken) return;
        _voipToken = token;
        await _pushRegister();
      case PushCall(:final call):
        await callPushed(call);
      case PushCallGone():
        callsGone();
      case PushCode(:final code):
        _pendingCode = code;
        await _pushCode();
      case PushOpened(:final thread):
        if (thread != null) {
          _openedThread = thread;
          await resolveOpenedChat();
        }
        await fetchMailboxNow();
    }
  }

  Future<void> _pushRegister() async {
    final t = _pushToken;
    if (t == null || !pushReady || !(mailbox?.enabled ?? false)) return;
    try {
      // UnifiedPush (Android, D-168, D-169): the endpoint comes with the Web Push keys the gateway encrypts to.
      final p256dh = t.p256dh, auth = t.auth;
      final keys = p256dh != null && auth != null ? PushKeys(p256dh: p256dh, auth: auth) : null;
      final voip = t.platform.startsWith('apns') ? _voipToken : null;
      mailbox = await daemon.pushRegister(platform: t.platform, token: t.token, app: t.app, keys: keys, voip: voip);
      safeNotify();
    } on XClientException catch (e) {
      debugPrint('push_register: ${e is XControlException ? e.code : e.runtimeType}');
      return;
    }
    await _pushCode();
  }

  Future<void> _pushCode() async {
    final code = _pendingCode;
    if (code == null || !pushReady || mailbox?.push == null) return;
    try {
      mailbox = await daemon.pushCode(code);
      _pendingCode = null;
      safeNotify();
    } on XClientException catch (e) {
      debugPrint('push_code: ${e is XControlException ? e.code : e.runtimeType}');
    }
  }
}
