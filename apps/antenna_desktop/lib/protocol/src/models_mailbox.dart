// SPDX-License-Identifier: AGPL-3.0-only
// Offline mailboxes (x-control/7, CONTROL §36, D-144; experimental; crates/antenna-proto/src/control/mailbox.rs): a
// part of models.dart, which holds the shared parsing helpers. Never a capability, a seed or a blob: only where this
// node's metadata goes and how its messages travel.

part of 'models.dart';

/// `failing[].code` values the window explains (anything else is the server's own refusal code).
abstract final class MailboxFailCode {
  /// The server failed the TLS check (D-148): the daemon does not use it.
  static const tls = 'mailbox_tls';

  /// The server could not be reached.
  static const network = 'network';
}

/// `mailbox`: the reply to `mailbox_set` and `mailbox_status` (and `mailbox_rotate`).
final class MailboxReply extends Reply {
  const MailboxReply({
    required this.enabled,
    this.servers = const [],
    this.trusted = const [],
    this.links = const [],
    this.failing = const [],
    this.push,
  });

  factory MailboxReply.fromJson(Json j) => MailboxReply(
        enabled: _bool(j, 'enabled'),
        servers: _strList(j, 'servers'),
        trusted: _strList(j, 'trusted'),
        links: [for (final l in _list(j, 'links')) MailboxLink.fromJson(l)],
        failing: [for (final f in _list(j, 'failing')) MailboxFailure.fromJson(f)],
        push: j['push'] is Map<String, Object?> ? PushStatus.fromJson(_obj(j, 'push')) : null,
      );

  /// The owner turned it on; off by default in the daemon.
  final bool enabled;

  /// This node's servers, in order (a self-signed one with its pins after `#`).
  final List<String> servers;

  /// Further servers this node writes to for contacts at levels 1–2.
  final List<String> trusted;

  /// One entry per contact.
  final List<MailboxLink> links;

  /// Servers whose last request failed (D-148); empty from a daemon before it.
  final List<MailboxFailure> failing;

  /// This device's registration for wakes (x-control/8, CONTROL §38, D-163); `null` when it has none, and from a
  /// daemon before it.
  final PushStatus? push;

  /// Nothing was ever set on this node: off, no servers of its own and none trusted. Turning it off keeps the lists,
  /// so an owner who turned it off is never read as "never set" (D-162).
  bool get neverSet => !enabled && servers.isEmpty && trusted.isEmpty;
}

/// A server whose last request failed.
final class MailboxFailure {
  const MailboxFailure({required this.server, required this.code});

  factory MailboxFailure.fromJson(Json j) => MailboxFailure(server: _str(j, 'server'), code: _str(j, 'code'));

  /// `https://host[:port]/`, without the pins.
  final String server;

  /// [MailboxFailCode], or the server's refusal code.
  final String code;
}

/// One contact's mailbox state (the fields the window reads; the rest of CONTROL §36 is for the CLI).
final class MailboxLink {
  const MailboxLink({
    required this.contact,
    this.peerFeature = false,
    this.writes = 'off',
    this.inMailbox = 0,
    this.sleeping = false,
  });

  factory MailboxLink.fromJson(Json j) => MailboxLink(
        contact: _str(j, 'contact'),
        peerFeature: _bool(j, 'peer_feature'),
        writes: _optStr(j, 'writes') ?? 'off',
        inMailbox: _optInt(j, 'in_mailbox') ?? 0,
        sleeping: _bool(j, 'sleeping'),
      );

  final String contact;

  /// The contact's node takes mailboxes (`mbx/1`).
  final bool peerFeature;

  /// `mailbox`, `outbox` or `off`: how this node writes to the contact while it is offline.
  final String writes;

  /// Queued messages that also wait in the contact's mailbox.
  final int inMailbox;

  /// The link's endpoint sleeps (levels 1–2, MAILBOX §9.5).
  final bool sleeping;
}

/// A device's registration for wakes through a push gateway (CONTROL §38, D-163). Never the token or a handle.
final class PushStatus {
  const PushStatus({required this.platform, required this.gateway, required this.state, this.boxes = 0, this.waiting = 0, this.error});

  factory PushStatus.fromJson(Json j) => PushStatus(
        platform: _str(j, 'platform'),
        gateway: _str(j, 'gateway'),
        state: _str(j, 'state'),
        boxes: _optInt(j, 'boxes') ?? 0,
        waiting: _optInt(j, 'waiting') ?? 0,
        error: _optStr(j, 'error'),
      );

  /// `apns` or `apns-sandbox`.
  final String platform;

  /// The gateway (`https://…/`).
  final String gateway;

  /// `verifying`, `on`, `failing` or `gone`.
  final String state;

  /// The mailboxes that wake this device, and those that do not yet.
  final int boxes;
  final int waiting;

  /// The last refusal while `failing` or `gone`.
  final String? error;
}

/// `mailbox_fetch` (x-control/8, D-163): the mailboxes were read.
final class MailboxFetchReply extends Reply {
  const MailboxFetchReply({required this.done, this.received = 0});

  factory MailboxFetchReply.fromJson(Json j) =>
      MailboxFetchReply(done: _bool(j, 'done'), received: _optInt(j, 'received') ?? 0);

  /// Every server was read once before the deadline.
  final bool done;

  /// Messages taken from the mailboxes by that read.
  final int received;
}
