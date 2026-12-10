// SPDX-License-Identifier: AGPL-3.0-only
// x-control/9 contacts (CONTROL §41, docs/proposals/CONTACTS.md §10) against a stand-in daemon on a real unix socket
// (no antennad needed): every request goes on the wire exactly as the contract shows it (the password only where a
// link is made or its level set; `kind` and `scanned` only when used, so an older daemon's strict parser never sees
// them); the replies and events parse, field for field and back to the same values; a contact without the new fields
// (an older daemon) is active and verified, while one that says how it was made but not whether it is verified is
// not shown as verified; an x-control/8 daemon refuses the v9 hello once, keeps working, and answers the new commands
// `unknown_command`.

// Not on Windows (D-135): its afunix.sys bugchecks the machine when a process with a unix socket connection ends.
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter_test/flutter_test.dart';

class _StandIn {
  _StandIn(this.versions, this.reply);
  final Set<String> versions;
  final Object Function(Map<String, Object?> req) reply;
  final hellos = <String>[];
  final requests = <Map<String, Object?>>[];
  late final Directory dir;
  late final ServerSocket server;

  String get path => '${dir.path}/antennad.sock';

  Future<void> start() async {
    dir = await Directory.systemTemp.createTemp('antenna-v9-');
    server = await ServerSocket.bind(InternetAddress(path, type: InternetAddressType.unix), 0);
    server.listen((s) {
      s.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
        final j = jsonDecode(line) as Map<String, Object?>;
        if (j['hello'] case final Map<String, Object?> h) {
          final proto = h['proto']! as String;
          hellos.add(proto);
          if (!versions.contains(proto)) {
            s.write('${jsonEncode({
              'err': {'code': 'bad_request', 'message': 'unsupported control protocol $proto'},
            })}\n');
            unawaited(s.close());
            return;
          }
          s.write('${jsonEncode({
            'hello_ok': {
              'daemon': 'antennad 0.1.4 (test)',
              'protocol': 'x/1',
              'state': 'unlocked',
              'role': 'owner',
              'proto': proto,
              'session': 'held',
            },
          })}\n');
        } else if (j['req'] case final Map<String, Object?> r) {
          requests.add(r);
          final out = reply(r);
          for (final m in out is List ? out : [{'ok': out}]) {
            s.write('${jsonEncode(m)}\n');
          }
        }
      });
    });
  }

  Future<void> stop() async {
    await server.close();
    await dir.delete(recursive: true);
  }
}

const _link = 'https://antenna.contact/#AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBB.relay';
final _linkId = 'cd' * 32;

Map<String, Object?> _contact(Map<String, Object?> extra) => {
      'label': 'Mia Chen',
      'link_id': _linkId,
      'trust': 2,
      'net_mode': 'relay_only',
      'role': 'joiner',
      'created_ms': 1791000000000,
      'peer_endpoint': 'ab' * 32,
      'local_endpoint': 'ef' * 32,
      ...extra,
    };

Object _reply(Map<String, Object?> r) => switch (r['cmd']) {
      'username_get' => {'type': 'username', 'name': 'Mia_Chen', 'state': 'shown'},
      // Kept, not confirmed by the directory yet (the additive `pending`)
      'username_set' => {'type': 'username', 'name': r['name'], 'state': 'shown', 'pending': true},
      'username_hide' => {'type': 'username', 'name': 'Mia_Chen', 'state': 'hidden', 'held_until': 1792000000},
      'username_remove' => {'type': 'username', 'state': 'none', 'held_until_ms': 1792000000000},
      'contact_add' when r['username'] == 'sam_lee' => {
          'type': 'pending',
          'id': 'p1',
          'contact': 'Sam Lee',
          'trust': 2,
          'created_ms': 1791000000000,
          'next_ms': 1791000030000,
          'expires_ms': 1791604800000,
          'waiting': 0,
        },
      'contact_add' => {
          'type': 'linked',
          'contact': 'Leo Park',
          'link_id': _linkId,
          'trust': 2,
          'net_mode': 'relay_only',
          'kx_group': 'X25519MLKEM768',
          'pairing_ms': 840,
          'state': 'requested',
          'via': 'username',
          'verified': false,
        },
      'invite' => {
          'type': 'invite_created',
          'id': 'inv1',
          'link': _link,
          'link_app': 'antenna://pair#AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBB.relay',
          'trust': 2,
          'net_mode': 'relay_only',
          'created_ms': 1791000000000,
          'expires_ms': 1791000600000,
          'phase': 'waiting',
        },
      'requests' => {
          'type': 'requests',
          'requests': [
            {'id': 'r1', 'contact': 'Leo Park', 'name': 'Leo Park', 'username': 'leo_park', 'via': 'username', 'created_ms': 1791000000000, 'messages': 2},
            {'id': 'r2', 'name': '', 'via': 'link', 'created': 1791000100, 'messages': 0},
          ],
        },
      'request_open' => {
          'type': 'request_messages',
          'id': r['id'],
          'messages': [
            {'id': 'm1', 'text': 'Hi, it is Leo from the climbing club', 'ts_ms': 1791000000500},
          ],
        },
      'request_accept' => {
          'type': 'linked',
          'contact': 'Leo Park',
          'link_id': _linkId,
          'trust': r['trust'],
          'net_mode': 'relay_only',
          'kx_group': 'X25519MLKEM768',
          'pairing_ms': 0,
          'state': 'active',
        },
      'request_decline' || 'request_block' => {'type': 'requests', 'requests': <Object>[]},
      'verify_code' => {
          'type': 'verify_code',
          'contact': 'Mia Chen',
          'verified': false,
          'via': 'link',
          'sas': '492051',
          'sas_emoji': '\u{1F436}\u{1F431}\u{1F981}\u{1F40E}\u{1F984}\u{1F437}',
          'qr': 'antenna://verify#${'Q' * 43}',
        },
      'verify_mark' => {'type': 'contacts', 'contacts': [_contact({'verified': true, 'via': 'username', 'state': 'active'})]},
      'contacts' => {
          'type': 'contacts',
          'contacts': [
            _contact({}),
            _contact({'label': 'Leo Park', 'via': 'username', 'state': 'requested'}),
            _contact({'label': 'Ana Silva', 'via': 'qr', 'verified': true, 'username': 'ana_silva'}),
          ],
          'pending': [
            {'id': 'p1', 'contact': 'Sam Lee', 'trust': 2, 'created_ms': 1, 'next_ms': 2, 'expires_ms': 3, 'waiting': 1},
          ],
        },
      _ => {
          'type': 'error',
        },
    };

void main() {
  test('x-control/9 on the wire: usernames, add by @name, invite kinds, requests, verification', () async {
    final d = _StandIn({'x-control/8', 'x-control/9'}, _reply);
    await d.start();
    try {
      final c = XControlClient(d.path);
      expect((await c.hello()).proto, 'x-control/9');

      final u = await c.usernameGet();
      expect(d.requests.last, {'cmd': 'username_get'});
      expect((u.name, u.shown, u.hidden, u.pending), ('Mia_Chen', true, false, false), reason: 'absent pending: false');
      final kept = await c.usernameSet('Mia_Chen');
      expect(d.requests.last, {'cmd': 'username_set', 'name': 'Mia_Chen'});
      expect((kept.name, kept.shown, kept.pending), ('Mia_Chen', true, true));
      final hidden = await c.usernameHide();
      expect(d.requests.last, {'cmd': 'username_hide'});
      expect((hidden.hidden, hidden.heldUntilMs), (true, 1792000000000), reason: 'seconds are read as seconds');
      final removed = await c.usernameRemove();
      expect(d.requests.last, {'cmd': 'username_remove'});
      expect((removed.name, removed.heldUntilMs), (null, 1792000000000));

      final added = await c.contactAdd('leo_park', trust: 2, password: 'pw') as LinkedReply;
      expect(d.requests.last, {'cmd': 'contact_add', 'username': 'leo_park', 'trust': 2, 'password': 'pw'});
      expect((added.contact, added.state, added.verified, added.via), ('Leo Park', 'requested', false, 'username'));
      await c.contactAdd('leo_park', trust: 3, password: '', label: 'Leo', name: 'Mia Chen');
      expect((d.requests.last['label'], d.requests.last['name']), ('Leo', 'Mia Chen'));
      final pending = await c.contactAdd('sam_lee', trust: 2, password: 'pw');
      expect(pending, isA<PendingReply>());
      final p = (pending as PendingReply).info;
      expect((p.id, p.contact, p.trust, p.expiresMs, p.waiting), ('p1', 'Sam Lee', 2, 1791604800000, 0));

      final link = await c.inviteOfKind(InviteKind.link, trust: 2, ttl: linkInviteTtl, password: 'pw');
      expect(d.requests.last, {
        'cmd': 'invite',
        'trust': 2,
        'ttl_secs': 7 * 24 * 3600,
        'label': null,
        'auto_confirm': false,
        'follow': false,
        'password': 'pw',
        'kind': 'link',
      });
      expect(link.link, _link);
      await c.inviteOfKind(InviteKind.qr, trust: 2, ttl: qrInviteTtl, password: '');
      expect((d.requests.last['kind'], d.requests.last['ttl_secs']), ('qr', 600));
      expect(d.requests.last.containsKey('short'), isFalse, reason: 'sent only when set: older daemons refuse it');
      await c.inviteOfKind(InviteKind.qr, trust: 2, ttl: qrInviteTtl, password: '', short: true);
      expect(d.requests.last['short'], isTrue);

      final list = await c.requests();
      expect(d.requests.last, {'cmd': 'requests'});
      expect(list.map((r) => (r.id, r.name, r.username, r.via, r.messages)), [
        ('r1', 'Leo Park', 'leo_park', 'username', 2),
        ('r2', '', null, 'link', 0),
      ]);
      expect(list.last.createdMs, 1791000100000, reason: '`created` in seconds');
      final msgs = await c.requestOpen('r1');
      expect(d.requests.last, {'cmd': 'request_open', 'id': 'r1'});
      expect((msgs.single.text, msgs.single.atMs), ('Hi, it is Leo from the climbing club', 1791000000500));
      final accepted = await c.requestAccept('r1', trust: 2, password: 'pw');
      expect(d.requests.last, {'cmd': 'request_accept', 'id': 'r1', 'trust': 2, 'password': 'pw'});
      expect((accepted as LinkedReply).state, 'active');
      expect(await c.requestDecline('r2'), isA<RequestsReply>());
      expect(d.requests.last, {'cmd': 'request_decline', 'id': 'r2'});
      await c.requestBlock('r2');
      expect(d.requests.last, {'cmd': 'request_block', 'id': 'r2'});

      final code = await c.verifyCode(_linkId);
      expect(d.requests.last, {'cmd': 'verify_code', 'contact': _linkId});
      expect((code.sas, code.qr!.startsWith('antenna://verify#'), code.pairedWithCode), ('492051', true, false));
      expect((code.contact, code.via, code.verified, code.sasEmoji!.isNotEmpty), ('Mia Chen', 'link', false, true));
      await c.verifyMark(_linkId, how: VerifyHow.code);
      expect(d.requests.last, {'cmd': 'verify_mark', 'contact': _linkId, 'how': 'code'});
      final marked = await c.verifyMark(_linkId, how: VerifyHow.qr, value: code.qr);
      expect(d.requests.last, {'cmd': 'verify_mark', 'contact': _linkId, 'how': 'qr', 'value': code.qr});
      expect((marked as ContactsReply).contacts.single.isVerified, isTrue);

      final contacts = await c.contacts();
      final byName = {for (final x in contacts) x.label: x};
      expect((byName['Mia Chen']!.state, byName['Mia Chen']!.isVerified, byName['Mia Chen']!.via), ('active', true, null),
          reason: 'no new fields: an older daemon, a link made with the code');
      expect((byName['Leo Park']!.state, byName['Leo Park']!.isVerified, byName['Leo Park']!.awaitingAcceptance),
          ('requested', false, true), reason: 'how it was made but not whether verified: not shown as verified');
      expect((byName['Ana Silva']!.isVerified, byName['Ana Silva']!.via, byName['Ana Silva']!.username),
          (true, 'qr', 'ana_silva'));
      final withPending = await c.contactsWithPending();
      expect(withPending.contacts, hasLength(3), reason: 'a pending contact is not a link');
      expect(withPending.pending.map((p) => (p.id, p.contact, p.waiting)), [('p1', 'Sam Lee', 1)]);
    } finally {
      await d.stop();
    }
  });

  test('join after a scan says so; nothing new goes to a daemon that did not ask for it', () {
    final plain = const JoinRequest(link: _link, trust: 2, password: 'pw').toJson();
    expect(plain.keys.toSet().intersection({'scanned', 'keep_trying', 'name'}), isEmpty);
    final v9 = const JoinRequest(link: _link, trust: 2, password: 'pw', keepTrying: true, name: 'Mia Chen').toJson();
    expect((v9['keep_trying'], v9['name']), (true, 'Mia Chen'));
    final scanned = const JoinRequest(link: _link, trust: 2, password: 'pw', scanned: true).toJson();
    expect(scanned['scanned'], isTrue);
    final invite = const InviteRequest(trust: 2, ttlSecs: 600, password: 'pw').toJson();
    expect(invite.containsKey('kind'), isFalse, reason: 'an x-control/8 daemon rejects unknown fields');
    expect(const InviteRequest(trust: 2, ttlSecs: 600, password: 'pw', kind: InviteKind.code).toJson()['kind'], 'code');
  });

  test('the replies and events of §41 parse; a pending join is a linked reply in the pending state', () {
    final pending = Reply.fromJson({
      'type': 'pending',
      'id': 'p2',
      'contact': 'Sam Lee',
      'trust': 3,
      'created_ms': 1,
      'next_ms': 2,
      'expires_ms': 3,
      'waiting': 0,
    });
    expect((pending as PendingReply).info.id, 'p2');
    final linked = Reply.fromJson({
      'type': 'linked',
      'contact': 'Leo Park',
      'link_id': _linkId,
      'trust': 2,
      'net_mode': 'relay_only',
      'kx_group': 'X25519MLKEM768',
      'pairing_ms': 900,
      'pair_version': 2,
      'via': 'qr',
      'verified': true,
      'state': 'active',
    }) as LinkedReply;
    expect((linked.via, linked.verified, linked.state), ('qr', true, 'active'));
    final v1 = Reply.fromJson({'type': 'verify_code'}) as VerifyCodeReply;
    expect(v1.pairedWithCode, isTrue, reason: 'a v1 link has no code to compare (§5.3)');

    final req = XEvent.fromJson({
      'kind': 'contact_request',
      'request': {'id': 'r9', 'name': 'Leo Park', 'via': 'username', 'created_ms': 5, 'messages': 1},
    });
    expect((req as ContactRequestEvent).request!.id, 'r9');
    expect((XEvent.fromJson({'kind': 'contact_request'}) as ContactRequestEvent).request, isNull);
    final acc = XEvent.fromJson({'kind': 'contact_accepted', 'contact': 'Leo Park', 'link_id': _linkId});
    expect((acc as ContactAcceptedEvent).linkId, _linkId);
    final st = XEvent.fromJson({'kind': 'contact_state', 'contact': 'Leo Park', 'link_id': _linkId, 'state': 'active', 'verified': true});
    expect(((st as ContactStateEvent).state, st.verified), ('active', true));
  });

  test('an x-control/8 daemon: one refused hello, then v8; the contacts commands answer unknown_command', () async {
    final d = _StandIn({'x-control/7', 'x-control/8'}, (r) => switch (r['cmd']) {
          'requests' => [
              {
                'err': {'code': 'unknown_command', 'message': 'unknown command `requests`'},
              },
            ],
          _ => _reply(r),
        });
    await d.start();
    try {
      final c = XControlClient(d.path);
      expect((await c.hello()).proto, 'x-control/8');
      expect(controlVersion(c.proto) >= contactsVersion, isFalse);
      await expectLater(c.requests(), throwsA(isA<XControlException>().having((e) => e.code, 'code', 'unknown_command')));
      expect(d.hellos, ['x-control/9', 'x-control/8', 'x-control/8']);
    } finally {
      await d.stop();
    }
  });
}
