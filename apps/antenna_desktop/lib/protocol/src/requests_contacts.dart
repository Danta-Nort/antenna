// SPDX-License-Identifier: AGPL-3.0-only
// Contacts (x-control/9, CONTROL §41, docs/proposals/CONTACTS.md §10; experimental): usernames, adding by `@name`,
// message requests and verification after the fact. A part of requests.dart. Every one is an owner command: none of
// them reaches agents (SPEC §9). The ones that create a link or set its level carry the owner password, as `join` and
// `trust` do (Q-12a), or a proof with one touch (D-131). A daemon older than x-control/9 answers `unknown_command`
// (or `bad_request` from its strict parser); the window sends none of them to it ([contactsVersion]).

part of 'requests.dart';

/// The first control protocol version with contacts (CONTROL §41): invite kinds, `join.scanned`, usernames,
/// `contact_add`, message requests, `verify_code` / `verify_mark`, and the contact fields `verified`, `via`, `state`.
const int contactsVersion = 9;

/// The kinds of invite (CONTACTS §4.1).
abstract final class InviteKind {
  /// A link that lives 7 days and works once; the contact arrives as a message request, not verified.
  static const link = 'link';

  /// The "My QR code" invite: 10 minutes, once; the contact is added at once, verified on both sides.
  static const qr = 'qr';

  /// Pairing v1: the 6-digit code compared at pairing time.
  static const code = 'code';
}

/// The lifetime of each kind as the window asks for it.
const Duration linkInviteTtl = Duration(days: 7);
const Duration qrInviteTtl = Duration(minutes: 10);

/// Any request of this file (the fake daemon routes them together).
sealed class ContactFlowRequest extends XRequest {
  const ContactFlowRequest();
}

/// The name the owner gives themselves (CONTROL §44, D-185): the daemon keeps it and tells every contact whose node
/// takes it; `''` removes it. Reply: `profile_name`.
final class ProfileNameSetRequest extends ContactFlowRequest {
  const ProfileNameSetRequest(this.name);
  final String name;
  @override
  String get cmd => 'profile_name_set';
  @override
  Json get fields => {'name': name};
}

/// This node's username and its state. Reply: `username`.
final class UsernameGetRequest extends ContactFlowRequest {
  const UsernameGetRequest();
  @override
  String get cmd => 'username_get';
  @override
  Json get fields => const {};
}

/// Take, change or show again [name] (without the `@`, as the person typed it). Reply: `username`.
final class UsernameSetRequest extends ContactFlowRequest {
  const UsernameSetRequest(this.name);
  final String name;
  @override
  String get cmd => 'username_set';
  @override
  Json get fields => {'name': name};
}

/// Who `@`[username] is before adding them (an x-control/9 addition, D-204): the person already here, or whether the
/// directory has the name. Adds nothing. Reply: `username_lookup`; an older daemon answers `bad_request`.
final class UsernameLookupRequest extends ContactFlowRequest {
  const UsernameLookupRequest(this.username);
  final String username;
  @override
  String get cmd => 'username_lookup';
  @override
  Json get fields => {'username': username};
}

/// Show the owner's name and picture with the `@name` to people who look it up, or not (D-207). Reply: `username`.
final class UsernameProfileRequest extends ContactFlowRequest {
  const UsernameProfileRequest({required this.shared});
  final bool shared;
  @override
  String get cmd => 'username_profile';
  @override
  Json get fields => {'shared': shared};
}

/// Remove the record from the directory and keep the name here. Reply: `username`.
final class UsernameHideRequest extends ContactFlowRequest {
  const UsernameHideRequest();
  @override
  String get cmd => 'username_hide';
  @override
  Json get fields => const {};
}

/// Remove the name (held for this node's key for 14 days). Reply: `username`.
final class UsernameRemoveRequest extends ContactFlowRequest {
  const UsernameRemoveRequest();
  @override
  String get cmd => 'username_remove';
  @override
  Json get fields => const {};
}

/// Look [username] up in the directory and pair with its address invite (CONTACTS §4.1). Reply: `linked` (state
/// `requested`, via `username`) or `pending` (the other side is not reachable yet); `not_found` when no one has it.
final class ContactAddRequest extends ContactFlowRequest {
  const ContactAddRequest(
      {required this.username, required this.trust, required this.password, this.label, this.name});
  final String username;
  final int trust;
  final String? label;

  /// The name the other side sees in the request.
  final String? name;
  final String password;
  @override
  String get cmd => 'contact_add';
  @override
  Json get fields => {'username': username, 'trust': trust, 'label': ?label, 'name': ?name, 'password': password};
}

/// An error report to the built-in Support contact (D-183; an owner session, no password): sent live over the Support
/// link's end-to-end path and kept nowhere. [report] is a content-free report (`antenna_proto::contact::DiagReport`):
/// the core refuses one that could carry a person (`bad_request`). Reply: `done`; `not_found` without Support,
/// `not_accepted` before it accepted.
final class SupportDiagRequest extends ContactFlowRequest {
  const SupportDiagRequest(this.report);
  final Json report;
  @override
  String get cmd => 'support_diag';
  @override
  Json get fields => {'report': report};
}

/// Stop a pending contact (an owner session): it stops trying and the messages written to it go. Reply: `contacts`
/// without it; `not_found` when there is no such pending contact.
final class PendingCancelRequest extends ContactFlowRequest {
  const PendingCancelRequest(this.id);
  final String id;
  @override
  String get cmd => 'pending_cancel';
  @override
  Json get fields => {'id': id};
}

/// The message requests waiting for the owner (no message text). Reply: `requests`.
final class RequestsRequest extends ContactFlowRequest {
  const RequestsRequest();
  @override
  String get cmd => 'requests';
  @override
  Json get fields => const {};
}

/// The waiting messages of one request, after the owner opened it. Reply: `request_messages`.
final class RequestOpenRequest extends ContactFlowRequest {
  const RequestOpenRequest(this.id);
  final String id;
  @override
  String get cmd => 'request_open';
  @override
  Json get fields => {'id': id};
}

/// Accept request [id] at level [trust] (the daemon's default is the invite's level; the window always sends the
/// owner's choice): the link becomes active and what waited appears. Reply: `linked` (`state: active`).
final class RequestAcceptRequest extends ContactFlowRequest {
  const RequestAcceptRequest({required this.id, required this.trust, required this.password});
  final String id;
  final int trust;
  final String password;
  @override
  String get cmd => 'request_accept';
  @override
  Json get fields => {'id': id, 'trust': trust, 'password': password};
}

/// Decline request [id]: deleted here, nothing is sent. Reply: `requests`.
final class RequestDeclineRequest extends ContactFlowRequest {
  const RequestDeclineRequest(this.id);
  final String id;
  @override
  String get cmd => 'request_decline';
  @override
  Json get fields => {'id': id};
}

/// Block request [id]: as decline, and the sender's proven `@name` is refused from now on. Reply: `requests`.
final class RequestBlockRequest extends ContactFlowRequest {
  const RequestBlockRequest(this.id);
  final String id;
  @override
  String get cmd => 'request_block';
  @override
  Json get fields => {'id': id};
}

/// The security code of [contact] (CONTACTS §5). Reply: `verify_code`.
final class VerifyCodeRequest extends ContactFlowRequest {
  const VerifyCodeRequest(this.contact);
  final String contact;
  @override
  String get cmd => 'verify_code';
  @override
  Json get fields => {'contact': contact};
}

/// How a link is marked verified: the owner compared the code, or scanned the other side's verify QR.
abstract final class VerifyHow {
  static const code = 'code';
  static const qr = 'qr';
}

/// Mark [contact] verified on this side: [how] `code` (the owner says the codes matched) or `qr` with [value], the
/// scanned `antenna://verify#…` text, which the daemon compares with its own in constant time (a wrong one is
/// `sas_mismatch` and marks nothing). Reply: `contacts` with that contact.
final class VerifyMarkRequest extends ContactFlowRequest {
  const VerifyMarkRequest({required this.contact, required this.how, this.value});
  final String contact;
  final String how;
  final String? value;
  @override
  String get cmd => 'verify_mark';
  @override
  Json get fields => {'contact': contact, 'how': how, 'value': ?value};
}

/// The read receipts switch (one for chats and groups). An older daemon answers `unknown_command`.
sealed class ReadReceiptsRequestBase extends XRequest {
  const ReadReceiptsRequestBase();
}

/// Where the switch stands. Reply: `read_receipts`.
final class ReadReceiptsRequest extends ReadReceiptsRequestBase {
  const ReadReceiptsRequest();
  @override
  String get cmd => 'read_receipts';
  @override
  Json get fields => const {};
}

/// Turn read receipts on or off (owner session, no password). Reply: `read_receipts`.
final class ReadReceiptsSetRequest extends ReadReceiptsRequestBase {
  const ReadReceiptsSetRequest(this.enabled);
  final bool enabled;
  @override
  String get cmd => 'read_receipts_set';
  @override
  Json get fields => {'enabled': enabled};
}

/// Answer a contact's request to restore the history its device lost (CONTROL §12, D-164 amended 2026-12-07; owner
/// session, no password): [allow] resends it, otherwise it is dropped. Reply: `restore`.
final class RestoreAnswerRequest extends XRequest {
  const RestoreAnswerRequest({required this.contact, required this.allow});
  final String contact;
  final bool allow;
  @override
  String get cmd => 'restore_answer';
  @override
  Json get fields => {'contact': contact, 'allow': allow};
}
