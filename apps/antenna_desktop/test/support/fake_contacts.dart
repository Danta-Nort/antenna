// SPDX-License-Identifier: AGPL-3.0-only
// The fake daemon's contacts (x-control/9, CONTROL §41, docs/proposals/CONTACTS.md §10): a username and a tiny
// directory, adding by `@name`, invites of a kind, message requests with their waiting messages, and the security code
// of a link. Below x-control/9 every command answers `unknown_command`, as an older daemon's does. The real pairing,
// directory and verification are the daemon's and are checked by its live tests; this only plays the contract.

import 'package:antenna_desktop/protocol/x_control.dart';

import 'fixtures.dart' show contact, fixedNow;

/// A request the fake holds: what `requests` lists and what `request_open` reveals.
final class FakeRequest {
  FakeRequest(this.info, this.messages);
  final RequestInfo info;
  final List<RequestMessage> messages;
}

mixin FakeContacts {
  /// The owner password check of the fake (records it; a proof was already checked).
  void checkOwnerPassword(String cmd, String password);

  /// The commands the fake was sent, in order.
  List<String> get calls;

  /// The control protocol version the fake speaks.
  int get protoVersion;

  List<ContactInfo> get contactList;
  set contactList(List<ContactInfo> v);

  /// This node's username.
  UsernameInfo username = const UsernameInfo();

  /// The owner's name the window handed over (`profile_name_set`, CONTROL §44); `null`: never.
  String? profileName;

  /// The directory: lower-case names of other people → the label their contact gets here.
  final directory = <String, String>{};

  /// Names someone else holds (`username_set` answers `name_taken`) and names held after removal (`name_held`).
  final takenNames = <String>{};
  final heldNames = <String>{};

  /// The directory does not answer: `username_set` and `username_remove` fail with `directory_unreachable`;
  /// `username_set` keeps the new name with `pending: true`, as the core does (a refusal keeps the old one).
  bool directoryDown = false;

  /// The directory has not confirmed the name yet: `username_set` keeps it and answers `pending: true`, as the core
  /// does when it cannot reach the directory (it publishes again by itself, and on `username_set` with the same name).
  bool directoryPending = false;

  /// The server answers but runs no directory: `username_set` and `contact_add` by name fail with
  /// `directory_not_served`.
  bool directoryNotServed = false;

  /// `contact_add` finds the name but the other side does not answer: a pending contact.
  bool addUnreachable = false;

  /// A daemon from before `username_lookup` (D-204): it answers `bad_request`, as its strict parser does.
  bool lookupUnknown = false;

  /// The names `username_lookup` was asked for, in order.
  final lookups = <String>[];

  /// What the directory profiles of people in [directory] say (D-207): their lookups come with these fields.
  final directoryProfiles = <String, ({String? display, String? kind, String? drawn, String? pictureBase64})>{};

  /// The owner shows the profile with the `@name` (D-207); `null`: a daemon from before it (no field, and
  /// `username_profile` is an unknown command).
  bool? profileShared = true;

  /// `username_profile` answers `directory_unreachable` (the choice is kept, as the core keeps it).
  bool profileDirectoryDown = false;

  /// A daemon from before short QR codes (PROTOCOL §29.9): `invite` with `short` is refused as an unknown field.
  bool shortUnknown = false;

  /// The directory did not take a short code's record: the invite comes without `qr`.
  bool shortNotPublished = false;

  /// The build has the Support contact (D-180): `contact_add antenna_support` adds it without a password, at level 2,
  /// and answers with it when it is there. Off: `not_found`, as a build without it answers.
  bool supportBuilt = false;

  /// The agent catalog of the node's directory (`agent_catalog`, CONTROL §48); `null`: a core from before it
  /// (`unknown_command`). Its agents (and its factory) are added by name at level 1–2 without a password, as the core
  /// does (D-205), and their contacts carry the name as their proven `username`.
  AgentCatalog? agentCatalog;

  /// `agent_catalog` fails as a core without a copy and without a connection does (`unavailable`).
  bool catalogDown = false;

  /// The history by link (the fake daemon's).
  Map<String, List<HistoryItem>> get historyMap;

  /// [username] arrived as an `@name` in a text from the catalog's assistant factory: the core adds it at level 1–2
  /// without the password (D-205, the factory's new assistant). The fake does not look at the time.
  bool factoryNamed(String username) {
    final factory = agentCatalog?.assistantFactory;
    final name = username.toLowerCase().replaceFirst('@', '');
    if (factory == null || name == factory) return false;
    final token = RegExp('(?<![A-Za-z0-9_])@${RegExp.escape(name)}(?![A-Za-z0-9_])', caseSensitive: false);
    return contactList.any((c) =>
        c.username == factory &&
        (historyMap[c.linkId] ?? const <HistoryItem>[]).any((m) => !m.outgoing && m.kind == 'text' && token.hasMatch(m.text)));
  }

  /// The error reports sent to Support (`support_diag`, D-183), in order.
  final diagReports = <Map<String, Object?>>[];

  /// The name the Support team saw in the request (`contact_add antenna_support`'s `name`).
  String? supportName;

  /// `contact_add antenna_support` as the core answers it: what exists, or a new link with the reserved `username`.
  Reply supportAdd(String? label, String? name) {
    if (!supportBuilt) throw const XControlException(XErrorCode.notFound, 'this build has no Support contact');
    supportName = name;
    final existing = contactList.where((c) => c.username == 'antenna_support').firstOrNull;
    final c = existing ??
        ContactInfo.fromJson({
          ..._json(contact(label ?? 'Antenna Support', 990, trust: 2, created: fixedNow)),
          'state': ContactState.requested,
          'via': ContactVia.username,
          'verified': false,
          'username': 'antenna_support',
        });
    if (existing == null) contactList = [...contactList, c];
    return LinkedReply.fromJson({
      'contact': c.label,
      'link_id': c.linkId,
      'trust': 2,
      'state': c.state,
      'via': ContactVia.username,
      'verified': false,
    });
  }

  /// The requests waiting here.
  final pendingRequests = <FakeRequest>[];

  /// How many more requests the fake says it holds back (`requests.held`); 0 is sent as nothing, as the daemon does.
  int heldRequests = 0;

  /// Contacts being added that keep trying (`contacts.pending`).
  final pendingContacts = <PendingInfo>[];

  /// Links whose `send` answers `waiting` (the request is out, not accepted yet), and what waits on each (by link ID,
  /// or by pending contact ID), in order.
  final holdSends = <String>{};
  final heldTexts = <String, List<String>>{};

  /// `contacts` with the pending list, as an x-control/9 daemon answers it.
  ContactsReply contactsReply() {
    calls.add('contacts');
    return ContactsReply(contactList, pending: List.of(pendingContacts));
  }

  /// The adder's send while the request waits: `sent {id: "", status: "waiting"}` (CONTROL §41); a text to an agent
  /// or with a topic is `not_accepted`.
  SentReply? heldSend(String linkId, String text, MessageAddress? address) {
    if (!holdSends.contains(linkId)) return null;
    if (address != null && (address.to != 'person' || address.topicId != null || address.topic != null)) {
      throw const XControlException('not_accepted', 'until the contact accepts the request only your text messages go');
    }
    heldTexts.putIfAbsent(linkId, () => []).add(text);
    return const SentReply(id: '', status: 'waiting', lamport: 0);
  }

  /// The pending contact [id], if [contact] names one (by ID or label).
  PendingInfo? pendingOf(String contact) =>
      pendingContacts.where((p) => p.id == contact || p.contact == contact).firstOrNull;

  /// `send` to a pending contact: it waits.
  SentReply pendingSend(PendingInfo p, String text) {
    calls.add('send');
    heldTexts.putIfAbsent(p.id, () => []).add(text);
    return const SentReply(id: '', status: 'waiting', lamport: 0);
  }

  /// Pending contacts added through the name's card (D-190): their texts go with the request to the server at once.
  final cardPending = <String>{};

  /// The waiting items of [key] (a link ID or a pending ID), as `history` gives them.
  List<HistoryItem> waitingItems(String key) => [
        for (final (i, t) in (heldTexts[key] ?? const <String>[]).indexed)
          HistoryItem.fromJson({
            'seq': 0,
            'id': cardPending.contains(key) ? 'request-${i + 1}' : 'waiting-${i + 1}',
            'direction': 'out',
            'kind': 'text',
            'text': t,
            'ts': fixedNow.millisecondsSinceEpoch ~/ 1000 + i,
            'local_ms': fixedNow.millisecondsSinceEpoch + i,
            'lamport': 0,
            'status': cardPending.contains(key) ? 'in_mailbox' : 'waiting',
          }),
      ];

  /// `history` of a pending contact: its waiting messages.
  HistoryReply pendingHistory(PendingInfo p) {
    calls.add('history');
    return HistoryReply(contact: p.contact, linkId: '', messages: waitingItems(p.id));
  }

  /// The pending contact [id] reached the inviter: a `requested` link with its label, and what waited moves to it.
  ContactInfo pairPending(String id, {int seq = 950}) {
    final p = pendingContacts.firstWhere((x) => x.id == id);
    pendingContacts.remove(p);
    final c = v9Contact(p.contact, seq, state: ContactState.requested, via: ContactVia.link, trust: p.trust);
    contactList = [...contactList, c];
    holdSends.add(c.linkId);
    heldTexts[c.linkId] = heldTexts.remove(id) ?? [];
    return c;
  }

  /// The security code per link (`verify_code`); a link without one was made with the code (v1).
  final verifyCodes = <String, VerifyCodeReply>{};

  /// Every contacts request, in order, as the window sent it.
  final contactRequests = <XRequest>[];

  /// The next contacts command raises this instead of answering.
  XControlException? contactsRefusal;

  /// The read receipts switch (one for chats and groups); `null` (the default, so existing frames stay as they are): a
  /// daemon from before it, which answers `unknown_command`.
  bool? readReceiptsOn;

  /// The next `read_receipts_set` raises this instead of answering.
  XControlException? readReceiptsRefusal;

  /// `read_receipts` and `read_receipts_set`.
  Reply readReceiptsCall(ReadReceiptsRequestBase r) {
    final on = readReceiptsOn;
    if (on == null) throw XControlException(XErrorCode.unknownCommand, 'unknown variant `${r.cmd}`');
    contactRequests.add(r);
    switch (r) {
      case ReadReceiptsRequest():
        return ReadReceiptsReply(on);
      case ReadReceiptsSetRequest(:final enabled):
        final refused = readReceiptsRefusal;
        if (refused != null) {
          readReceiptsRefusal = null;
          throw refused;
        }
        readReceiptsOn = enabled;
        return ReadReceiptsReply(enabled);
    }
  }

  /// The owner's answers to restore requests (D-164 amended 2026-12-07), as the window sent them.
  final restoreAnswers = <RestoreAnswerRequest>[];

  /// The next `restore_answer` raises this instead of answering.
  XControlException? restoreRefusal;

  /// `restore_answer`: the request goes from the contact, as the daemon's does; none there is `bad_request`.
  Reply restoreAnswerCall(RestoreAnswerRequest r) {
    restoreAnswers.add(r);
    if (restoreRefusal case final e?) {
      restoreRefusal = null;
      throw e;
    }
    final i = contactList.indexWhere((c) => c.linkId == r.contact || c.label == r.contact);
    if (i < 0 || contactList[i].restore == null) {
      throw XControlException(XErrorCode.badRequest, 'there is no restore request from this contact');
    }
    final c = contactList[i];
    contactList = [...contactList]..[i] = c.copyWith(restore: (request: null));
    return RestoreReply(contact: c.label, allowed: r.allow);
  }

  int _invites = 0;

  T lastContact<T extends XRequest>() => contactRequests.whereType<T>().last;

  void _v9(String cmd) {
    calls.add(cmd);
    if (protoVersion < contactsVersion) throw XControlException(XErrorCode.unknownCommand, 'unknown command `$cmd`');
    if (contactsRefusal case final e?) {
      contactsRefusal = null;
      throw e;
    }
  }

  /// A contact of x-control/9 for [label]: its state, how it was made, whether it is verified.
  ContactInfo v9Contact(String label, int seq,
          {String state = ContactState.active, String via = ContactVia.username, bool verified = false, int trust = 2}) =>
      _with(contact(label, seq, trust: trust, created: fixedNow), state: state, via: via, verified: verified);

  ContactInfo _with(ContactInfo c, {required String state, required String via, required bool verified}) =>
      ContactInfo.fromJson({
        ...c.raw.isEmpty ? _json(c) : c.raw,
        'state': state,
        'via': via,
        'verified': verified,
      });

  Map<String, Object?> _json(ContactInfo c) => {
        'label': c.label,
        'link_id': c.linkId,
        'trust': c.trust,
        'net_mode': c.netMode,
        'role': c.role,
        'created_ms': c.createdMs,
        'peer_endpoint': c.peerEndpoint,
        'local_endpoint': c.localEndpoint,
      };

  /// The invite of `invite {follow: false, kind}`.
  Reply inviteOfKind(InviteRequest r) {
    _v9('invite');
    checkOwnerPassword('invite', r.password);
    contactRequests.add(r);
    if (r.short && shortUnknown) {
      throw const XControlException(XErrorCode.badRequest, 'control: unknown field `short`, expected one of …');
    }
    _invites++;
    final now = fixedNow.millisecondsSinceEpoch;
    return InviteCreatedReply(InviteInfo(
      id: 'inv$_invites',
      link: 'https://antenna.contact/#${'k' * 43}$_invites.${'s' * 43}.relay',
      qr: r.short && !shortNotPublished ? 'HTTPS://ANTENNA.CONTACT/#${'T' * 25}$_invites.${'F' * 26}' : null,
      trust: r.trust,
      netMode: 'relay_only',
      createdMs: now,
      expiresMs: now + r.ttlSecs * 1000,
      phase: 'waiting',
    ));
  }

  Future<Reply> contactsCall(ContactFlowRequest r) async {
    _v9(r.cmd);
    contactRequests.add(r);
    switch (r) {
      case ProfileNameSetRequest(:final name):
        profileName = name;
        return UnknownReply('profile_name', {'type': 'profile_name', 'name': name});
      case UsernameGetRequest():
        return UsernameReply(username);
      case UsernameSetRequest(:final name):
        if (directoryNotServed) throw const XControlException('directory_not_served', 'no directory on this server');
        if (directoryDown) {
          // As the core does: no answer keeps the new name, not published yet (a refusal keeps the old one)
          username = UsernameInfo(name: name, state: 'shown', pending: true, profileShared: profileShared);
          throw const XControlException('directory_unreachable', 'the directory did not answer');
        }
        final lower = name.toLowerCase();
        if (takenNames.contains(lower)) throw const XControlException('name_taken', 'the name is taken');
        if (heldNames.contains(lower)) throw const XControlException('name_held', 'the name is held');
        username = UsernameInfo(name: name, state: 'shown', pending: directoryPending, profileShared: profileShared);
        return UsernameReply(username);
      case UsernameHideRequest():
        username = UsernameInfo(name: username.name, state: 'hidden', profileShared: profileShared);
        return UsernameReply(username);
      case UsernameProfileRequest(:final shared):
        if (profileShared == null) {
          throw const XControlException(XErrorCode.badRequest, 'control: unknown variant `username_profile`');
        }
        profileShared = shared;
        username = UsernameInfo(
            name: username.name,
            state: username.state,
            heldUntilMs: username.heldUntilMs,
            directory: username.directory,
            pending: username.pending,
            profileShared: shared);
        if (profileDirectoryDown) throw const XControlException('directory_unreachable', 'the directory did not answer');
        return UsernameReply(username);
      case UsernameRemoveRequest():
        if (directoryDown) throw const XControlException('directory_unreachable', 'the directory did not answer');
        username = UsernameInfo(heldUntilMs: fixedNow.add(const Duration(days: 14)).millisecondsSinceEpoch);
        return UsernameReply(username);
      case UsernameLookupRequest(username: final asked):
        if (lookupUnknown) throw const XControlException(XErrorCode.badRequest, 'control: unknown variant `username_lookup`');
        final name = asked.replaceFirst('@', '').toLowerCase();
        lookups.add(name);
        // As the core: the owner's own name and the person here by their proven @name first, without the directory
        if (username.name?.toLowerCase() == name && username.state != 'none') {
          return UsernameLookupReply(UsernameLookup(username: name, found: true, own: true));
        }
        final here = contactList
            .where((c) =>
                c.username?.toLowerCase() == name &&
                (c.state == ContactState.active || c.state == ContactState.requested))
            .firstOrNull;
        if (here != null) return UsernameLookupReply(UsernameLookup(username: name, found: true, linkId: here.linkId));
        if (directoryNotServed) throw const XControlException('directory_not_served', 'no directory on this server');
        if (directoryDown) throw const XControlException('directory_unreachable', 'the directory did not answer');
        final p = directoryProfiles[name];
        return UsernameLookupReply(UsernameLookup.fromJson({
          'username': name,
          'found': directory.containsKey(name),
          'display': ?p?.display,
          'kind': ?p?.kind,
          'drawn': ?p?.drawn,
          'picture_base64': ?p?.pictureBase64,
        }));
      case SupportDiagRequest(:final report):
        if (!supportBuilt) throw const XControlException(XErrorCode.notFound, 'no Support contact');
        diagReports.add(report);
        return const DoneReply(DaemonState.unknown);
      case ContactAddRequest(:final username, :final label, :final name) when username == 'antenna_support':
        return supportAdd(label, name);
      case AgentCatalogRequest():
        final c = agentCatalog;
        if (c == null) throw const XControlException(XErrorCode.unknownCommand, 'unknown command "agent_catalog"');
        if (catalogDown) throw const XControlException('unavailable', 'the agent catalog could not be fetched');
        return UnknownReply('agent_catalog', {'type': 'agent_catalog', 'catalog': c.toJson()});
      // As the core (D-205): a catalog agent, its factory, or an @name the factory itself just sent, at level 1–2
      case ContactAddRequest(:final username, :final trust)
          when trust <= 2 &&
              (agentCatalog?.agent(username) != null ||
                  agentCatalog?.assistantFactory == username.toLowerCase() ||
                  factoryNamed(username)):
        final at = username.toLowerCase();
        final existing = contactList.where((c) => c.username == at).firstOrNull;
        if (existing != null) {
          return LinkedReply.fromJson({'contact': existing.label, 'link_id': existing.linkId, 'trust': trust, 'state': existing.state});
        }
        final label = directory[at] ?? '@$at';
        final c = ContactInfo.fromJson({
          ..._json(contact(label, 900 + contactList.length, trust: trust, created: fixedNow)),
          'state': ContactState.requested,
          'via': ContactVia.username,
          'verified': false,
          'username': at,
        });
        contactList = [...contactList, c];
        return LinkedReply.fromJson(
            {'contact': c.label, 'link_id': c.linkId, 'trust': trust, 'state': c.state, 'via': ContactVia.username});
      case ContactAddRequest(:final username, :final trust, :final password):
        checkOwnerPassword('contact_add', password);
        if (directoryNotServed) throw const XControlException('directory_not_served', 'no directory on this server');
        final label = directory[username.toLowerCase()];
        if (label == null) throw const XControlException(XErrorCode.notFound, 'no such name');
        if (addUnreachable) {
          final now = fixedNow.millisecondsSinceEpoch;
          final p = PendingInfo(
              id: 'p${pendingContacts.length + 1}',
              contact: label,
              trust: trust,
              createdMs: now,
              nextMs: now + 30000,
              expiresMs: now + 7 * 24 * 3600 * 1000);
          pendingContacts.add(p);
          return PendingReply(p);
        }
        final c = v9Contact(label, 900 + contactList.length, state: ContactState.requested, trust: trust);
        contactList = [...contactList, c];
        return LinkedReply.fromJson({
          'contact': label,
          'link_id': c.linkId,
          'trust': trust,
          'state': c.state,
          'via': ContactVia.username,
          'verified': false,
        });
      case RequestsRequest():
        return RequestsReply([for (final q in pendingRequests) q.info], held: heldRequests);
      case RequestOpenRequest(:final id):
        final q = _request(id);
        return RequestMessagesReply(id: id, messages: q.messages);
      case RequestAcceptRequest(:final id, :final trust, :final password):
        checkOwnerPassword('request_accept', password);
        final q = _request(id);
        pendingRequests.remove(q);
        final c = v9Contact(q.info.name, 800 + contactList.length,
            via: q.info.via, verified: q.info.via == ContactVia.qr, trust: trust);
        contactList = [...contactList, c];
        return LinkedReply.fromJson({'contact': c.label, 'link_id': c.linkId, 'trust': trust, 'state': 'active'});
      case RequestDeclineRequest(:final id) || RequestBlockRequest(:final id):
        pendingRequests.remove(_request(id));
        return RequestsReply([for (final q in pendingRequests) q.info], held: heldRequests);
      case PendingCancelRequest(:final id):
        final p = pendingContacts.where((x) => x.id == id).firstOrNull;
        if (p == null) throw const XControlException(XErrorCode.notFound, 'no such pending contact');
        pendingContacts.remove(p);
        heldTexts.remove(id);
        return ContactsReply(contactList, pending: List.of(pendingContacts));
      case VerifyCodeRequest(:final contact):
        return verifyCodes[contact] ?? const VerifyCodeReply();
      case VerifyMarkRequest(:final contact, :final how, :final value):
        if (how == VerifyHow.qr && value != verifyCodes[contact]?.qr) {
          throw const XControlException('verify_mismatch', 'the scanned code is not this link\'s');
        }
        final i = contactList.indexWhere((c) => c.linkId == contact);
        if (i < 0) throw const XControlException(XErrorCode.notFound, 'no such contact');
        final c = contactList[i].copyWith(verified: true);
        contactList = [...contactList]..[i] = c;
        return ContactsReply([c]);
    }
  }

  FakeRequest _request(String id) => pendingRequests.firstWhere((q) => q.info.id == id,
      orElse: () => throw const XControlException(XErrorCode.notFound, 'no such request'));
}
