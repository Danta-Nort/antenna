// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's offline mailbox (x-control/7, CONTROL §36): the settings `mailbox_set` stores, the state
// `mailbox_status` gives, and failing servers the test chooses. With [mailboxCommands] off the fake answers like a
// daemon from before mailboxes (`unknown_command`). Delivery through a real server is in the live test.

import 'dart:async';

import 'package:antenna_desktop/protocol/x_control.dart';

mixin FakeMailbox {
  /// The owner password check of the fake (records it; a proof was already checked).
  void checkOwnerPassword(String cmd, String password);

  /// The commands the fake was sent, in order.
  List<String> get calls;

  /// `false`: a daemon built before mailboxes.
  bool mailboxCommands = true;

  bool mailboxEnabled = false;
  List<String> mailboxServers = [];
  List<String> mailboxTrusted = [];
  List<MailboxFailure> mailboxFailing = [];

  /// Every `mailbox_set`, in order: (enabled, the servers given joined by spaces, or `null` when none were given).
  final mailboxSets = <(bool, String?)>[];

  /// Raised by the next `mailbox_set` instead of a reply.
  XControlException? mailboxRefusal;

  /// The device's registration for wakes (D-163): what `push_register` and `push_code` set.
  PushStatus? pushStatus;

  /// Every `push_register` (platform, token, app) and `push_code` (the code), in order.
  final pushRegisters = <(String, String, String)>[];

  /// The Web Push keys each registration carried (UnifiedPush, D-169), `null` for APNs.
  final pushKeys = <PushKeys?>[];
  /// The PushKit VoIP token each registration carried (D-209), `null` without one.
  final pushVoips = <String?>[];
  final pushCodes = <String>[];

  /// How many `mailbox_fetch` calls came, and what the next answers.
  int mailboxFetches = 0;
  MailboxFetchReply mailboxFetchReply = const MailboxFetchReply(done: true);

  /// A slow network: `mailbox_fetch` answers only once this completes.
  Completer<void>? mailboxFetchGate;

  MailboxReply _mailbox() => MailboxReply(
        enabled: mailboxEnabled,
        servers: List.of(mailboxServers),
        trusted: List.of(mailboxTrusted),
        failing: List.of(mailboxFailing),
        push: pushStatus,
      );

  void _mailboxCommand(String cmd) {
    calls.add(cmd);
    if (!mailboxCommands) throw XControlException(XErrorCode.unknownCommand, 'unknown command `$cmd`');
  }

  Future<MailboxReply> mailboxSet(
      {required bool enabled, List<String>? servers, List<String>? trusted, String? password}) async {
    _mailboxCommand('mailbox_set');
    if (enabled) checkOwnerPassword('mailbox_set', password ?? '');
    if (mailboxRefusal case final e?) {
      mailboxRefusal = null;
      throw e;
    }
    mailboxSets.add((enabled, servers?.join(' ')));
    if (servers != null) mailboxServers = List.of(servers);
    if (trusted != null) mailboxTrusted = List.of(trusted);
    if (enabled && mailboxServers.isEmpty && mailboxTrusted.isEmpty) {
      throw const XControlException(XErrorCode.badRequest, 'name at least one server');
    }
    mailboxEnabled = enabled;
    return _mailbox();
  }

  Future<MailboxReply> mailboxStatus() async {
    _mailboxCommand('mailbox_status');
    return _mailbox();
  }

  Future<MailboxReply> pushRegister(
      {required String platform, required String token, required String app, PushKeys? keys, String? voip}) async {
    _mailboxCommand('push_register');
    if (!mailboxEnabled) throw const XControlException(XErrorCode.badRequest, 'the mailbox is off');
    pushRegisters.add((platform, token, app));
    pushKeys.add(keys);
    pushVoips.add(voip);
    final gateway = mailboxServers.isEmpty ? '' : mailboxServers.first;
    pushStatus ??= PushStatus(platform: platform, gateway: gateway, state: 'verifying');
    return _mailbox();
  }

  Future<MailboxReply> pushCode(String code) async {
    _mailboxCommand('push_code');
    pushCodes.add(code);
    final p = pushStatus;
    if (p == null) throw const XControlException(XErrorCode.badRequest, 'push_register first');
    pushStatus = PushStatus(platform: p.platform, gateway: p.gateway, state: 'on', boxes: 1);
    return _mailbox();
  }

  Future<MailboxReply> pushOff() async {
    _mailboxCommand('push_off');
    pushStatus = null;
    return _mailbox();
  }

  Future<MailboxFetchReply> mailboxFetch({int? timeoutMs}) async {
    _mailboxCommand('mailbox_fetch');
    mailboxFetches++;
    await mailboxFetchGate?.future;
    return mailboxFetchReply;
  }
}
