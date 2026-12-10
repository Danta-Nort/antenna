// SPDX-License-Identifier: AGPL-3.0-only
// Contacts (x-control/9, CONTROL §41, docs/proposals/CONTACTS.md §10; experimental): the replies and events of usernames,
// message requests and verification after the fact. A part of models.dart. Parsing is lenient about what it does not
// need (the contract is young): a missing optional field gives a neutral value, never a guess that looks like proof
// (an unknown `verified` is "not verified" only from a daemon that speaks x-control/9, see [ContactInfo.isVerified]).

part of 'models.dart';

/// Where a contact stands (CONTACTS §6.1). A daemon older than x-control/9 sends none: every link it has is [active].
abstract final class ContactState {
  /// The adder's side: no pairing yet (the other side unreachable); messages wait in this node's store. Such a
  /// contact is not a link: it comes in `contacts.pending` ([PendingInfo]), and in `contact_state` events.
  static const pending = 'pending';

  /// A pending contact the inviter refused, or whose 7 days passed (`contact_state` only).
  static const failed = 'failed';
  static const expired = 'expired';

  /// The owner stopped a pending contact (`pending_cancel`; `contact_state` only).
  static const cancelled = 'cancelled';

  /// The adder's side: paired; the other side has not accepted the request yet.
  static const requested = 'requested';

  /// The receiver's side: a message request, shown only in "Message requests".
  static const request = 'request';

  /// An ordinary contact.
  static const active = 'active';
}

/// How a link was made (`via`, CONTACTS §4): a link, an `@name`, a QR code in person, or the verification code (v1).
abstract final class ContactVia {
  static const link = 'link';
  static const username = 'username';
  static const qr = 'qr';
  static const code = 'code';
}

/// Unix time in milliseconds from a field that may be seconds or milliseconds (`created`, `held_until`): the contract
/// of CONTACTS §10 names the fields but not the unit, so anything below 10¹² is taken as seconds.
int? _msOf(Json j, String msKey, String key) {
  final ms = _optInt(j, msKey);
  if (ms != null) return ms;
  final v = _optInt(j, key);
  if (v == null) return null;
  return v < 1000000000000 ? v * 1000 : v;
}

/// This node's username (`username` reply of `username_get`, `username_set`, `username_hide`, `username_remove`).
final class UsernameInfo {
  const UsernameInfo(
      {this.name, this.state = 'none', this.heldUntilMs, this.directory, this.pending = false, this.profileShared});

  factory UsernameInfo.fromJson(Json j) => UsernameInfo(
        name: switch (_optStr(j, 'name')) { final n? when n.isNotEmpty => n, _ => null },
        state: _optStr(j, 'state') ?? (_optStr(j, 'name') == null ? 'none' : 'shown'),
        heldUntilMs: _msOf(j, 'held_until_ms', 'held_until'),
        directory: _optStr(j, 'directory'),
        pending: _bool(j, 'pending'),
        profileShared: switch (j['profile_shared']) { final bool b => b, _ => null },
      );

  /// The directory the name is published in.
  final String? directory;

  /// As the person typed it (case kept), without the `@`; `null` when there is none.
  final String? name;

  /// `shown` (in the directory), `hidden` (kept here, not in the directory), `none`.
  final String state;

  /// A removed or hidden name is held for this node's key until then (CONTACTS §7.1): nobody else can take it.
  final int? heldUntilMs;

  /// `shown`, but the directory has not confirmed it yet (an x-control/9 addition; absent: confirmed): the name is kept
  /// on this node, which publishes it again by itself with backoff and on `username_set` with the same name.
  final bool pending;

  /// Whether the owner's name and picture are shown with the `@name` to people who look it up (D-207);
  /// `null` from an older daemon, which publishes none (the switch is not offered then).
  final bool? profileShared;

  bool get shown => name != null && state == 'shown';
  bool get hidden => name != null && state == 'hidden';

  @override
  String toString() => 'UsernameInfo($state${pending ? ', pending' : ''})';
}

/// `username`.
final class UsernameReply extends Reply {
  const UsernameReply(this.info);
  final UsernameInfo info;
}

/// The group a request came for (D-197).
final class RequestGroup {
  const RequestGroup({required this.groupId, required this.name});

  factory RequestGroup.fromJson(Json j) => RequestGroup(groupId: _str(j, 'group_id'), name: _optStr(j, 'name') ?? '');

  final String groupId;

  /// The group's name as this node keeps it.
  final String name;
}

/// Who an `@name` is before adding them (`username_lookup`, an x-control/9 addition, CONTROL §41, D-204). Someone not
/// here yet comes with what their directory profile says (D-207), when they show one: their own name, kind and picture,
/// display only. An older daemon or directory gives none of these.
final class UsernameLookup {
  const UsernameLookup(
      {required this.username,
      required this.found,
      this.linkId,
      this.pending,
      this.own = false,
      this.display,
      this.kind,
      this.drawn,
      this.picture});

  factory UsernameLookup.fromJson(Json j) => UsernameLookup(
        username: _optStr(j, 'username') ?? '',
        found: _bool(j, 'found'),
        linkId: switch (_optStr(j, 'link_id')) { final l? when l.isNotEmpty => l, _ => null },
        pending: switch (_optStr(j, 'pending')) { final p? when p.isNotEmpty => p, _ => null },
        own: _bool(j, 'own'),
        display: switch (_optStr(j, 'display')) { final d? when d.trim().isNotEmpty => d, _ => null },
        kind: _optStr(j, 'kind'),
        drawn: switch (_optStr(j, 'drawn')) { final d? when d.isNotEmpty => d, _ => null },
        picture: _jpegOf(_optStr(j, 'picture_base64')),
      );

  /// The daemon's JPEG, or `null` for anything that is not one (a malformed field shows initials, never an error).
  static Uint8List? _jpegOf(String? b64) {
    if (b64 == null || b64.isEmpty) return null;
    try {
      final b = base64Decode(b64);
      return b.length > 3 && b[0] == 0xff && b[1] == 0xd8 ? b : null;
    } on FormatException {
      return null;
    }
  }

  /// Canonical: lower case, no `@`.
  final String username;

  /// Someone has the name (the directory's record checked out, or the person is already here, or it is the owner's).
  final bool found;

  /// The person is a contact here already by this proven `@name` (D-193): adding them gives this link back.
  final String? linkId;

  /// This node's pending add of the person.
  final String? pending;

  /// The owner's own name.
  final bool own;

  /// The name the person gives themselves in their directory profile (D-207): their own word.
  final String? display;

  /// `person` or `agent`, from the directory profile.
  final String? kind;

  /// A drawn picture's id from the directory profile; drawn only when the catalog has it.
  final String? drawn;

  /// The profile's photo as the daemon made it again from its pixels (a JPEG).
  final Uint8List? picture;
}

/// `username_lookup`.
final class UsernameLookupReply extends Reply {
  const UsernameLookupReply(this.info);
  final UsernameLookup info;
}

/// A message request waiting for the owner (`requests`, the `contact_request` event). No message text: that comes only
/// from `request_open`, after the owner taps the request (CONTACTS §1).
final class RequestInfo {
  const RequestInfo({
    required this.id,
    this.contact = '',
    required this.name,
    this.username,
    this.via = ContactVia.link,
    required this.createdMs,
    this.messages = 0,
    this.group,
    this.nameLikeContact = false,
  });

  factory RequestInfo.fromJson(Json j) => RequestInfo(
        id: _str(j, 'id'),
        contact: _optStr(j, 'contact') ?? '',
        name: _optStr(j, 'name') ?? '',
        username: switch (_optStr(j, 'username')) { final u? when u.isNotEmpty => u, _ => null },
        via: _optStr(j, 'via') ?? ContactVia.link,
        createdMs: _msOf(j, 'created_ms', 'created') ?? 0,
        messages: _optInt(j, 'messages') ?? _optInt(j, 'message_count') ?? 0,
        group: j['group'] is Map<String, Object?> ? RequestGroup.fromJson(_obj(j, 'group')) : null,
        nameLikeContact: _bool(j, 'name_like_contact'),
      );

  final String id;

  /// The local label of the link (the accepted contact's name in the list).
  final String contact;

  /// The name the sender gave (their word, at most 64 characters; may be empty).
  final String name;

  /// The sender's `@name`, only when the daemon checked their proof against the directory (CONTACTS §6.3).
  final String? username;

  /// [ContactVia]: `link` or `username` (they found this node's `@name`); a QR scanned in person makes no request.
  final String via;
  final int createdMs;

  /// How many messages wait (at most 3).
  final int messages;

  /// The group whose link they came through: they want to join it (D-197); accepting invites them to it.
  final RequestGroup? group;

  /// The name they gave is the name one of the owner's contacts shows (the daemon compares, CONTACTS §6.4 as amended
  /// 2026-12-05): the screens say they are not that contact. A daemon before it sends nothing: `false`.
  final bool nameLikeContact;

  @override
  String toString() => 'RequestInfo($id, via $via, $messages)';
}

/// `requests`.
final class RequestsReply extends Reply {
  const RequestsReply(this.requests, {this.held = 0});
  final List<RequestInfo> requests;

  /// More requests the daemon holds back while the list is full (CONTACTS §4.1 as amended 2026-12-05): they come into
  /// the list as the owner answers these. A daemon before it sends nothing: 0.
  final int held;
}

/// One waiting message of a request (`request_open`): text only (CONTACTS §6.4).
final class RequestMessage {
  const RequestMessage({required this.id, required this.text, required this.atMs});

  factory RequestMessage.fromJson(Json j) => RequestMessage(
        id: _optStr(j, 'id') ?? '',
        text: _optStr(j, 'text') ?? '',
        atMs: _msOf(j, 'ts_ms', 'ts') ?? _optInt(j, 'received_ms') ?? 0,
      );

  final String id;
  final String text;
  final int atMs;
}

/// `request_messages`: the waiting messages of one request, after the owner opened it.
final class RequestMessagesReply extends Reply {
  const RequestMessagesReply({required this.id, required this.messages});

  factory RequestMessagesReply.fromJson(Json j) => RequestMessagesReply(
        id: _optStr(j, 'id') ?? '',
        messages: [for (final m in _list(j, 'messages')) RequestMessage.fromJson(m)],
      );

  final String id;
  final List<RequestMessage> messages;
}

/// `verify_code`: the security code of a link (CONTACTS §5): [sas] the 6 digits of `SAS(TH)`, [qr] the
/// `antenna://verify#…` value of its QR. Both absent for a link made with pairing v1: its `TH` was never stored, and it
/// was verified when it was made (§5.3).
final class VerifyCodeReply extends Reply {
  const VerifyCodeReply({this.sas, this.qr, this.verified = false, this.contact = '', this.via, this.sasEmoji});

  factory VerifyCodeReply.fromJson(Json j) => VerifyCodeReply(
        sas: switch (_optStr(j, 'sas')) { final s? when s.isNotEmpty => s, _ => null },
        sasEmoji: _optStr(j, 'sas_emoji'),
        qr: switch (_optStr(j, 'qr')) { final q? when q.isNotEmpty => q, _ => null },
        verified: _bool(j, 'verified'),
        contact: _optStr(j, 'contact') ?? '',
        via: _optStr(j, 'via'),
      );

  /// The contact's label.
  final String contact;

  /// How the link was made ([ContactVia]).
  final String? via;
  final String? sas;

  /// The same code as animals (the window draws them from the digits).
  final String? sasEmoji;
  final String? qr;

  /// The link is already marked verified on this side.
  final bool verified;

  /// A v1 link: verified when it was made, nothing to compare now.
  bool get pairedWithCode => sas == null && qr == null;

  @override
  String toString() => 'VerifyCodeReply(${pairedWithCode ? 'v1' : 'v2'})';
}

/// `contact_request`: a new message request arrived (the event carries no message text).
final class ContactRequestEvent extends XEvent {
  const ContactRequestEvent(this.request);

  factory ContactRequestEvent.fromJson(Json j) {
    final inner = _obj(j, 'request');
    final r = inner.isNotEmpty ? inner : j;
    return ContactRequestEvent(r['id'] is String ? RequestInfo.fromJson(r) : null);
  }

  /// `null` when the event did not say which (the window asks `requests` again either way).
  final RequestInfo? request;
}

/// `contact_accepted`: the other side accepted this node's request; what waited goes now.
final class ContactAcceptedEvent extends XEvent {
  const ContactAcceptedEvent({required this.contact, required this.linkId});

  factory ContactAcceptedEvent.fromJson(Json j) =>
      ContactAcceptedEvent(contact: _optStr(j, 'contact') ?? '', linkId: _optStr(j, 'link_id') ?? '');

  final String contact;
  final String linkId;
}

/// `contact_state`: a contact moved between [ContactState]s or was verified.
final class ContactStateEvent extends XEvent {
  const ContactStateEvent({required this.contact, required this.linkId, this.state, this.verified});

  factory ContactStateEvent.fromJson(Json j) => ContactStateEvent(
        contact: _optStr(j, 'contact') ?? '',
        linkId: _optStr(j, 'link_id') ?? '',
        state: _optStr(j, 'state'),
        verified: j['verified'] is bool ? j['verified']! as bool : null,
      );

  final String contact;
  final String linkId;
  final String? state;
  final bool? verified;
}

/// A pending contact (x-control/9, CONTACTS §4.1): a join or an `@name` that could not reach the other side yet and
/// keeps trying (30 s doubling to 15 minutes, for 7 days). Not a link yet: it has no link ID; it is addressed by its
/// [id] for `send` and `history`, whose messages all wait (`waiting-<n>`) until it pairs and they move to the link.
final class PendingInfo {
  const PendingInfo({
    required this.id,
    required this.contact,
    required this.trust,
    required this.createdMs,
    required this.nextMs,
    required this.expiresMs,
    this.waiting = 0,
  });

  factory PendingInfo.fromJson(Json j) => PendingInfo(
        id: _str(j, 'id'),
        contact: _optStr(j, 'contact') ?? '',
        trust: _optInt(j, 'trust') ?? 2,
        createdMs: _optInt(j, 'created_ms') ?? 0,
        nextMs: _optInt(j, 'next_ms') ?? 0,
        expiresMs: _optInt(j, 'expires_ms') ?? 0,
        waiting: _optInt(j, 'waiting') ?? 0,
      );

  /// ID: the contact of `send` and `history`, and what `pending_cancel` takes.
  final String id;

  /// The label the contact will get.
  final String contact;
  final int trust;
  final int createdMs;

  /// The next try, Unix ms.
  final int nextMs;

  /// When it gives up, Unix ms.
  final int expiresMs;

  /// Messages written to it that wait.
  final int waiting;

  @override
  String toString() => 'PendingInfo($id)';
}

/// `pending`: the reply of a `join` with `keep_trying` or of `contact_add` when the other side was not reachable.
final class PendingReply extends Reply {
  const PendingReply(this.info);
  final PendingInfo info;
}

/// `read_receipts`: the owner's one switch for read receipts in chats and groups, mutual as Signal's and WhatsApp's:
/// off, this node sends none and shows nobody's (the daemon does both).
final class ReadReceiptsReply extends Reply {
  const ReadReceiptsReply(this.enabled);
  final bool enabled;
}

/// Event `read_receipts` (owner only): another window or the phone turned the switch.
final class ReadReceiptsEvent extends XEvent {
  const ReadReceiptsEvent(this.enabled);
  final bool enabled;
}
