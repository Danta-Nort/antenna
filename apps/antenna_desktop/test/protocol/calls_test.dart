// SPDX-License-Identifier: AGPL-3.0-only
// Calls and relays on the wire (x-control/7, CONTROL §35; the shapes of crates/antenna-proto/src/control/calls.rs):
// the requests go out with exactly their fields, the replies and events parse (and an older daemon's missing fields
// fall back to the safe side), and no credential or candidate reaches a `toString`.

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter_test/flutter_test.dart';

const _sdp = 'v=0\r\na=fingerprint:sha-256 AB:CD\r\n';

void main() {
  test('call requests carry exactly their fields', () {
    expect(const CallServersRequest('bob').fields, {'contact': 'bob'});
    expect(const CallServersRequest('bob', call: 'ab').fields, {'contact': 'bob', 'call': 'ab'});
    expect(const CallStartRequest(contact: 'bob', video: true, sdp: _sdp).fields, {
      'contact': 'bob',
      'media': 'video',
      'sdp': _sdp,
    });
    expect(const CallAnswerRequest(call: 'ab', sdp: _sdp).cmd, 'call_answer');
    const c = CallCandidate(candidate: 'candidate:1 1 udp 1 192.0.2.10 50000 typ host', mid: '0', index: 0);
    expect(const CallIceRequest(call: 'ab', candidates: [c]).fields, {
      'call': 'ab',
      'candidates': [
        {'candidate': 'candidate:1 1 udp 1 192.0.2.10 50000 typ host', 'mid': '0', 'index': 0},
      ],
    });
    expect(const CallIceRequest(call: 'ab', end: true).fields['end'], true);
    expect(const CallRenegotiateRequest(call: 'ab', kind: 'offer', sdp: _sdp).cmd, 'call_renegotiate');
    expect(const CallHangupRequest(call: 'ab', reason: 'declined').fields, {'call': 'ab', 'reason': 'declined'});
    expect(const CallsRequest().cmd, 'calls');
    expect(const RelayGrantShareRequest(id: 'home', contact: 'bob', any: true).fields, {
      'id': 'home',
      'contact': 'bob',
      'scope': 'any',
    });
    expect(const RelayGrantUnshareRequest(id: 'home', contact: 'bob').cmd, 'relay_grant_unshare');
  });

  test('call replies and events parse; missing fields fall back to the safe side', () {
    final s = Reply.fromJson({
      'type': 'call_servers',
      'servers': [
        {
          'urls': ['turns:relay.example.net:443?transport=tcp'],
          'username': '1790043200:5f2c9a1e0b7d4c33',
          'credential': 'MZA3N6TRKDqXdn8RR8vvETxeF9s=',
          'expires': 1790043200,
        },
      ],
      'policy': 'all',
    }) as CallServersReply;
    expect(s.relayOnly, isFalse);
    expect(s.servers.single.toWebRtc()['username'], '1790043200:5f2c9a1e0b7d4c33');
    expect(s.servers.single.toString(), isNot(contains('MZA3')));
    final unknownPolicy = Reply.fromJson({'type': 'call_servers', 'servers': <Object?>[]}) as CallServersReply;
    expect(unknownPolicy.relayOnly, isTrue);

    final info = {
      'call': '00112233445566778899aabbccddeeff',
      'contact': 'bob',
      'link_id': 'ab',
      'direction': 'incoming',
      'media': 'video',
      'phase': 'incoming',
      'relay_only': false,
      'started_ms': 5,
      'offer_sdp': _sdp,
    };
    final r = Reply.fromJson({'type': 'call', ...info}) as CallReply;
    expect(r.info.video, isTrue);
    expect(r.info.outgoing, isFalse);
    expect(r.info.offerSdp, _sdp);
    expect(r.info.toString(), isNot(contains('fingerprint')));
    // relay_only absent (an unexpected daemon): taken as relay only
    expect(CallInfo.fromJson({'call': 'ab'}).relayOnly, isTrue);
    final list = Reply.fromJson({
      'type': 'calls',
      'calls': [info],
    }) as CallsReply;
    expect(list.calls.single.contact, 'bob');

    final e = XEvent.fromJson({'kind': 'call', ...info}) as CallEvent;
    expect(e.info.phase, CallPhase.incoming);
    final ice = XEvent.fromJson({
      'kind': 'call_signal',
      'call': 'ab',
      'contact': 'bob',
      'signal': {
        'ice': {
          'candidates': [
            {'candidate': 'candidate:3 1 udp 1 198.51.100.4 49200 typ relay', 'mid': '0'},
          ],
          'end': true,
        },
      },
    }) as CallSignalEvent;
    expect(ice.candidates.single.mid, '0');
    expect(ice.candidatesEnd, isTrue);
    expect(ice.answerSdp, isNull);
    expect(ice.candidates.single.toString(), isNot(contains('198.51')));
    final ans = XEvent.fromJson({
      'kind': 'call_signal',
      'call': 'ab',
      'signal': {
        'answer': {'sdp': _sdp},
      },
    }) as CallSignalEvent;
    expect(ans.answerSdp, _sdp);

    final g = Reply.fromJson({
      'type': 'relay_grants',
      'own': [
        {
          'id': 'home',
          'urls': ['turns:relay.example.net:443?transport=tcp'],
          'rev': 2,
          'shared': [
            {'contact': 'bob', 'link_id': 'ab', 'scope': 'any', 'delivered': true},
          ],
        },
      ],
      'received': [
        {'id': 'fam', 'from': 'carol', 'urls': <Object?>[], 'rev': 1, 'scope': 'link'},
      ],
    }) as RelayGrantsReply;
    expect(g.own.single.shared.single.delivered, isTrue);
    expect(g.received.single.from, 'carol');
  });
}
