// SPDX-License-Identifier: AGPL-3.0-only
// A failed call's report (CALLS.md §2.9) carries kinds, counts and times only: fed candidates, relays, stats reports
// and device facts full of addresses, ports, relay names and credentials, the text holds none of them, nor the
// contact's name; what it is for (the steps, the end, whether the offer reached the contact, the path kinds) is there.

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:antenna_desktop/state/call_report.dart';
import 'package:flutter_test/flutter_test.dart';

final _ipv4 = RegExp(r'\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b');
final _ipv6 = RegExp(r'\b[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{0,4}){2,7}\b');

const _name = 'Emily Carter';

/// Everything a real call could hand the report, with addresses, a relay's name and its credentials in every field.
CallTrace _trace() {
  final t = CallTrace()
    ..offerReached = true
    ..endedBy = CallEndedBy.path;
  t.setRelays(const [
    IceServer(
        urls: ['turns:relay7.example.com:443?transport=tcp', 'turn:203.0.113.77:3478?transport=udp'],
        username: '1767225600:a1b2c3d4',
        credential: 'c2VjcmV0LWNyZWRlbnRpYWw=',
        expires: 1767225600),
  ]);
  for (final c in [
    'candidate:1 1 udp 2122260223 192.168.1.23 54321 typ host generation 0',
    'candidate:2 1 udp 1686052607 203.0.113.5 61000 typ srflx raddr 192.168.1.23 rport 54321',
    'candidate:3 1 udp 41885439 203.0.113.77 50000 typ relay raddr 203.0.113.5 rport 61000',
    'candidate:4 1 tcp 1518280447 2001:db8::1 9 typ host tcptype active',
  ]) {
    t.countSent(CallCandidate(candidate: c, mid: '0', index: 0));
  }
  t.countReceived(const CallCandidate(
      candidate: 'candidate:9 1 udp 41885439 198.51.100.200 3478 typ relay raddr 198.51.100.9 rport 4000', mid: '0'));
  t.mark('offer_reached');
  t.mark('ringing');
  t.path = CallPathFacts.fromStats([
    (
      id: 'L1',
      type: 'local-candidate',
      values: {
        'candidateType': 'relay',
        'protocol': 'udp',
        'relayProtocol': 'tls',
        'address': '203.0.113.77',
        'ip': '203.0.113.77',
        'port': 50000,
        'url': 'turns:relay7.example.com:443',
        'networkType': 'cellular',
      }
    ),
    (
      id: 'R1',
      type: 'remote-candidate',
      values: {'candidateType': 'host', 'protocol': 'udp', 'address': '2001:db8::42', 'port': 1234}
    ),
    (
      id: 'P1',
      type: 'candidate-pair',
      values: {
        'state': 'succeeded',
        'nominated': true,
        'localCandidateId': 'L1',
        'remoteCandidateId': 'R1',
        'currentRoundTripTime': 0.085,
      }
    ),
    (
      id: 'P2',
      type: 'candidate-pair',
      values: {'state': 'failed', 'localCandidateId': 'L1', 'remoteCandidateId': 'R1'}
    ),
    (
      id: 'T1',
      type: 'transport',
      values: {'selectedCandidatePairId': 'P1', 'bytesSent': 1200, 'bytesReceived': 0, 'dtlsCipher': 'TLS_AES'}
    ),
  ]);
  return t;
}

String _report({Map<String, String>? device}) => callReport(
      trace: _trace(),
      outgoing: true,
      video: false,
      relayOnly: false,
      reason: 'failed',
      callId: '0123456789abcdef0123456789abcdef',
      device: device ??
          const {
            'build': '263520000',
            'os': 'iOS 26.1',
            'device': 'iPhone17,2',
            'network': 'wifi',
          },
    );

void main() {
  test('the report holds no address, port, relay name, credential or contact name', () {
    final r = _report();
    expect(_ipv4.hasMatch(r), isFalse, reason: r);
    expect(_ipv6.hasMatch(r), isFalse, reason: r);
    for (final secret in [
      'relay7',
      'example.com',
      '54321',
      '61000',
      '50000',
      '3478',
      'a1b2c3d4',
      'c2VjcmV0',
      _name,
      'Emily',
      '0123456789abcdef0123456789abcdef',
    ]) {
      expect(r, isNot(contains(secret)), reason: 'leaked "$secret" in:\n$r');
    }
  });

  test('device facts outside their shapes are dropped, an address among them too', () {
    final r = _report(device: const {
      'build': '203.0.113.5',
      'os': 'iOS 203.0.113.5',
      'device': 'Emily Carter\'s iPhone',
      'network': 'wifi 192.168.1.1',
      'ip': '203.0.113.5',
    });
    expect(_ipv4.hasMatch(r), isFalse, reason: r);
    expect(r, isNot(contains('Emily')));
    expect(r, contains('build unknown'));
    expect(r, contains('system: unknown'));
  });

  test("an Android phone's facts keep their shapes; a name, an address or a host never passes as its make and model",
      () {
    for (final (device, kept) in [
      ('Google Pixel 8 Pro', true),
      ('samsung SM-S918B', true),
      ('Google sdk_gphone64_arm64', true),
      ('Google Pixel Fold', true),
      ('HMD Global Nokia 7.2', true),
      ('motorola moto g(30)', true),
      ('Emily Carter', false),
      ("Google Emily's Pixel", false),
      ('Google 203.0.113.5', false),
      ('Google relay7.example.com', false),
      ('Google Pixel 8 relay7 example com x', false),
    ]) {
      final r = _report(
          device: {'build': '263520000', 'os': 'Android 16', 'device': device, 'network': 'cellular low-data'});
      expect(r.contains('system: Android 16, $device'), kept, reason: r);
      if (!kept) expect(r, contains('system: Android 16\n'), reason: r);
      expect(r, contains('build 263520000'));
      expect(r, contains('network: cellular low-data'));
    }
    // An iPhone's report keeps the iPhone's shape: an Android make and model is not one
    expect(_report(device: const {'os': 'iOS 26.1', 'device': 'Google Pixel 8'}), contains('system: iOS 26.1\n'));
  });

  test("Android's version comes from the phone, never from the Linux kernel Dart reports there", () {
    expect(computerFacts(system: 'android', version: 'Linux 6.6.30-android15-8-gdd9c02ccfe27 #1 SMP PREEMPT'), isEmpty);
    expect(computerFacts(system: 'macos', version: 'Version 26.1 (Build 25B78)'), {'os': 'macOS 26.1'});
    expect(computerFacts(system: 'linux', version: 'Linux 6.8.0-137-generic'), isEmpty);
  });

  test('what it is for: the end, who ended it, the offer, the steps and the path kinds', () {
    final r = _report();
    expect(r, contains('ended: failed (by path)'));
    expect(r, contains('offer reached the contact: yes'));
    expect(r, contains('ref 01234567'));
    expect(r, contains('system: iOS 26.1, iPhone17,2'));
    expect(r, contains('network: wifi'));
    expect(r, contains('relays given: turns/tcp, turn/udp'));
    expect(r, matches(RegExp(r'steps \(ms after start\): offer_reached \d+, ringing \d+')));
    expect(r, contains('candidates sent: host/tcp 1, host/udp 1, relay/udp 1, srflx/udp 1'));
    expect(r, contains('candidates received: relay/udp 1'));
    expect(r, contains('local candidates (stats): relay/udp via tls 1'));
    expect(r, contains('pairs: failed 1, succeeded 1'));
    expect(r, contains('selected pair: relay/udp via tls → host/udp, rtt 85 ms'));
    expect(r, contains('bytes: sent 1200, received 0'));
  });

  test('an offer that did not reach the contact says why; an incoming call has no offer of its own', () {
    final t = CallTrace()
      ..offerReached = false
      ..startError = 'network';
    final out = callReport(
        trace: t, outgoing: true, video: true, relayOnly: true, reason: 'error', callId: null, device: const {});
    expect(out, contains('offer reached the contact: no (network)'));
    expect(out, contains('relay only: yes'));
    expect(out, contains('stats: none'));
    final inc = callReport(
        trace: CallTrace(),
        outgoing: false,
        video: false,
        relayOnly: false,
        reason: 'failed',
        callId: null,
        device: const {});
    expect(inc, contains('offer reached the contact: n/a (incoming)'));
  });

  test('iOS stats after the path died: no pairs at the end, the path comes from the snapshot taken as it dropped', () {
    // Shaped like the WebRTC SDK's RTCStatisticsReport on iOS (flutter_webrtc passes `values` as they are): libwebrtc
    // lists remote candidates only through pairs, and deletes the pairs once their checks time out after `failed`.
    const local = (
      id: 'I+pR3lay1',
      type: 'local-candidate',
      values: <Object?, Object?>{
        'transportId': 'T01',
        'networkType': 'wifi',
        'address': '203.0.113.77',
        'port': 50000,
        'protocol': 'udp',
        'relayProtocol': 'udp',
        'candidateType': 'relay',
        'priority': 41885439,
        'url': 'turn:relay7.example.com:3478?transport=udp',
        'foundation': '3',
        'usernameFragment': 'aB1c',
        'vpn': false,
        'networkAdapterType': 'wifi',
      }
    );
    const transport = (
      id: 'T01',
      type: 'transport',
      values: <Object?, Object?>{
        'bytesSent': 121766326,
        'bytesReceived': 118269950,
        'dtlsState': 'connected',
        'iceState': 'failed',
        'iceRole': 'controlling',
        'iceLocalUsernameFragment': 'aB1c',
        'selectedCandidatePairChanges': 1,
      }
    );
    final atDrop = CallPathFacts.fromStats([
      local,
      (
        id: 'I+rem0te1',
        type: 'remote-candidate',
        values: <Object?, Object?>{
          'transportId': 'T01',
          'address': '198.51.100.200',
          'port': 3478,
          'protocol': 'udp',
          'candidateType': 'relay',
          'priority': 41885439,
          'usernameFragment': 'Zz9y',
        }
      ),
      (
        id: 'CP+pR3lay1_+rem0te1',
        type: 'candidate-pair',
        values: <Object?, Object?>{
          'transportId': 'T01',
          'localCandidateId': 'I+pR3lay1',
          'remoteCandidateId': 'I+rem0te1',
          'state': 'succeeded',
          'priority': 179897811087998975,
          'nominated': true,
          'writable': false,
          'bytesSent': 121000000,
          'currentRoundTripTime': 0.042,
          'availableOutgoingBitrate': 1500000.0,
        }
      ),
      (id: 'T01', type: 'transport', values: {...transport.values, 'selectedCandidatePairId': 'CP+pR3lay1_+rem0te1'}),
    ]);
    final t = CallTrace()..keepPath(atDrop);
    final atEnd = CallPathFacts.fromStats([local, transport]);
    expect(atEnd.pairs, isEmpty, reason: 'the end alone says nothing about the path: the bug in the 16:53 report');
    t.path = atEnd.withEarlier(t.lastPath, t.lastPathMs);
    final r = callReport(
        trace: t, outgoing: true, video: true, relayOnly: true, reason: 'failed', callId: null, device: const {});
    expect(r, contains('remote candidates (stats): relay/udp 1'));
    expect(r, contains('pairs: succeeded 1'));
    expect(r, contains('selected pair: relay/udp via udp → relay/udp, rtt 42 ms'));
    expect(r, contains('bytes: sent 121766326, received 118269950'));
    expect(r, matches(RegExp(r'path stats from: \d+ ms')));
    expect(r, contains('network: wifi'));
    expect(_ipv4.hasMatch(r), isFalse, reason: r);
    for (final secret in ['relay7', 'aB1c', 'Zz9y', '50000', '3478']) {
      expect(r, isNot(contains(secret)), reason: r);
    }
  });

  test('the quality block from iOS-shaped inbound-rtp and outbound-rtp: rates, freezes, concealment, codec', () {
    final t = CallTrace()
      ..marks['path_connected'] = 1000
      ..marks['ended'] = 61000; // 60 s of media
    t.path = CallPathFacts.fromStats([
      (
        id: 'CIT01_96_level-id=180',
        type: 'codec',
        values: <Object?, Object?>{'mimeType': 'video/H265', 'payloadType': 96, 'clockRate': 90000, 'transportId': 'T01'}
      ),
      (id: 'CIT01_111', type: 'codec', values: <Object?, Object?>{'mimeType': 'audio/opus', 'payloadType': 111}),
      (
        id: 'OT01V1234',
        type: 'outbound-rtp',
        values: <Object?, Object?>{
          'kind': 'video',
          'ssrc': 1234,
          'mid': '1',
          'codecId': 'CIT01_96_level-id=180',
          'bytesSent': 18000000,
          'framesSent': 1770,
          'framesEncoded': 1771,
          'frameWidth': 1920,
          'frameHeight': 1080,
          'qpSum': 49588,
          'qualityLimitationReason': 'bandwidth',
          'encoderImplementation': 'VideoToolbox',
          'trackIdentifier': '6F1E2D3C-AAAA-4BBB-8CCC-1234567890AB',
        }
      ),
      (
        id: 'IT01V5678',
        type: 'inbound-rtp',
        values: <Object?, Object?>{
          'kind': 'video',
          'codecId': 'CIT01_96_level-id=180',
          'bytesReceived': 15000000,
          'framesDecoded': 1740,
          'qpSum': 52200,
          'frameWidth': 1080,
          'frameHeight': 1920,
          'freezeCount': 2,
          'totalFreezesDuration': 1.25,
          'decoderImplementation': 'VideoToolbox',
          'trackIdentifier': '0A1B2C3D-AAAA-4BBB-8CCC-1234567890AB',
        }
      ),
      (
        id: 'OT01A1',
        type: 'outbound-rtp',
        values: <Object?, Object?>{'kind': 'audio', 'codecId': 'CIT01_111', 'bytesSent': 240000}
      ),
      (
        id: 'IT01A2',
        type: 'inbound-rtp',
        values: <Object?, Object?>{
          'kind': 'audio',
          'codecId': 'CIT01_111',
          'bytesReceived': 225000,
          'concealedSamples': 23040,
          'totalSamplesReceived': 2880000,
        }
      ),
    ]);
    final r = callReport(
        trace: t, outgoing: true, video: true, relayOnly: false, reason: 'failed', callId: null, device: const {});
    expect(r, contains('media time: 60 s connected'));
    expect(r,
        contains('video sent: H265, 1920x1080 at the end, 29.5 fps, 2400 kbit/s, avg QP 28.0, limited by bandwidth'));
    expect(r,
        contains('video received: H265, 1080x1920 at the end, 29.0 fps, 2000 kbit/s, avg QP 30.0, '
            'freezes 2.0/min (1.3 s in all)'));
    expect(r, contains('audio sent: opus, 32 kbit/s'));
    expect(r, contains('audio received: opus, 30 kbit/s, concealed 0.8 %'));
    for (final secret in ['VideoToolbox', '6F1E2D3C', '0A1B2C3D', 'level-id']) {
      expect(r, isNot(contains(secret)), reason: r);
    }
  });

  test('kinds come from closed lists', () {
    expect(candidateKind('candidate:1 1 UDP 1 203.0.113.5 5000 typ host'), 'host/udp');
    expect(candidateKind('garbage 203.0.113.5'), 'other/other');
    expect(relayKind('turn:203.0.113.5:3478'), 'turn/udp');
    expect(relayKind('turns:relay.example.com:443?transport=tcp'), 'turns/tcp');
    expect(relayKind('https://203.0.113.5'), 'other/udp');
  });
}
