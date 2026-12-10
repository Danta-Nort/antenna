// SPDX-License-Identifier: AGPL-3.0-only
// The SFU's signalling (D-210, sfu_signal.dart): the protobuf wire format by hand (field numbers of LiveKit's
// protocol 16), the join URL, and a connection against a fake SFU: the join first, the rest in order, the renewed
// token kept, Leave on close. The same code against a real LiveKit: live_group_call_test.dart.

import 'dart:async';
import 'dart:typed_data';

import 'package:antenna_desktop/protocol/x_control.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Socket implements SfuSocket {
  final _in = StreamController<List<int>>();
  final List<Uint8List> sent = [];
  bool closed = false;
  @override
  Stream<List<int>> get frames => _in.stream;
  @override
  void send(Uint8List bytes) => sent.add(bytes);
  @override
  Future<void> close() async => closed = true;
  void push(PbWriter w) => _in.add(w.toBytes());
}

PbWriter _participant(String sid, String identity, {int state = 1}) => PbWriter()
  ..string(1, sid)
  ..string(2, identity)
  ..int64(3, state);

void main() {
  test('varints, strings and nested messages round-trip; unknown fields are skipped', () {
    final w = PbWriter()
      ..int64(1, 300)
      ..int64(2, -1)
      ..string(3, 'héllo')
      ..message(4, PbWriter()..string(1, 'inner'))
      ..message(4, PbWriter()..string(1, 'second'))
      ..bytes(99, [1, 2, 3]);
    final b = w.toBytes();
    // 300 = 0xac 0x02 after the key 0x08; -1 is ten bytes, as protobuf writes an int64
    expect(b.sublist(0, 3), [0x08, 0xac, 0x02]);
    expect(b.sublist(3, 14), [0x10, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01]);
    final m = PbMessage.parse(b);
    expect(m.int64(1), 300);
    expect(m.int64(2), -1);
    expect(m.string(3), 'héllo');
    expect([for (final x in m.messages(4)) x.string(1)], ['inner', 'second']);
    expect(m.string(7), '', reason: 'an absent string is empty, as in proto3');
    expect(m.bytes(99), [1, 2, 3]);
  });

  test('a truncated message is refused, never read past its end', () {
    expect(() => PbMessage.parse([0x1a, 0x05, 0x61]), throwsA(isA<XProtocolException>()));
    expect(() => PbMessage.parse([0x08, 0xff]), throwsA(isA<XProtocolException>()));
    expect(() => PbMessage.parse([0x0b]), throwsA(isA<XProtocolException>()), reason: 'wire type 3 (groups)');
  });

  test('requests carry LiveKit\'s field numbers', () {
    // SignalRequest.trickle = 3 { candidateInit = 1, target = 2 (SUBSCRIBER = 1) }
    expect(SfuRequest.trickle('c', SfuTarget.subscriber), [0x1a, 0x05, 0x0a, 0x01, 0x63, 0x10, 0x01]);
    // The publisher target is 0, which proto3 leaves out
    expect(SfuRequest.trickle('c', SfuTarget.publisher), [0x1a, 0x03, 0x0a, 0x01, 0x63]);
    // SignalRequest.offer = 1 { type = 1, sdp = 2 }
    final o = PbMessage.parse(SfuRequest.offer('v=0')).message(1)!;
    expect((o.string(1), o.string(2)), ('offer', 'v=0'));
    // SignalRequest.answer = 2 { …, id = 3 }
    final a = PbMessage.parse(SfuRequest.answer('v=0', id: 7)).message(2)!;
    expect((a.string(1), a.int64(3)), ('answer', 7));
    // SignalRequest.add_track = 4 { cid 1, name 2, type 3, source 8, encryption 14 = GCM }
    final t = PbMessage.parse(SfuRequest.addTrack(cid: 'mic', type: SfuTrackType.audio)).message(4)!;
    expect((t.string(1), t.int64(3), t.int64(8), t.int64(14)), ('mic', 0, 2, 1));
    final v = PbMessage.parse(SfuRequest.addTrack(cid: 'cam', type: SfuTrackType.video, width: 1920)).message(4)!;
    expect((v.int64(3), v.int64(4), v.int64(8)), (1, 1920, 1));
    // mute = 5 { sid 1, muted 2 }, leave = 8, ping_req = 16 { timestamp 1 }
    final mu = PbMessage.parse(SfuRequest.mute('TR_1', muted: true)).message(5)!;
    expect((mu.string(1), mu.boolean(2)), ('TR_1', true));
    expect(SfuRequest.leave(), [0x42, 0x00]);
    expect(PbMessage.parse(SfuRequest.ping(1234)).message(16)!.int64(1), 1234);
  });

  test('responses: join, the two descriptions, trickle, updates, published tracks, a token, leave', () {
    final join = SfuResponse.decode((PbWriter()
          ..message(
              1,
              PbWriter()
                ..message(2, _participant('PA_me', '00000000000000aa'))
                ..message(3, _participant('PA_b', '00000000000000bb'))
                ..boolean(6, true)
                ..int64(10, 15)
                ..int64(11, 5)))
        .toBytes());
    expect(join, isA<SfuJoin>());
    final j = join as SfuJoin;
    expect((j.participant.identity, j.others.single.identity, j.subscriberPrimary, j.pingInterval, j.pingTimeout),
        ('00000000000000aa', '00000000000000bb', true, 5, 15));

    final answer = SfuResponse.decode((PbWriter()..message(2, PbWriter()..string(1, 'answer')..string(2, 'A'))).toBytes());
    expect(answer, isA<SfuDescription>().having((d) => d.target, 'target', SfuTarget.publisher));
    final offer =
        SfuResponse.decode((PbWriter()..message(3, PbWriter()..string(1, 'offer')..string(2, 'O')..int64(3, 4))).toBytes());
    expect(offer, isA<SfuDescription>().having((d) => (d.target, d.sdp, d.id), 'offer', (SfuTarget.subscriber, 'O', 4)));
    final trickle =
        SfuResponse.decode((PbWriter()..message(4, PbWriter()..string(1, '{}')..int64(2, 1))).toBytes()) as SfuTrickle;
    expect(trickle.target, SfuTarget.subscriber);

    final update = SfuResponse.decode((PbWriter()
          ..message(
              5,
              PbWriter()
                ..message(
                    1,
                    _participant('PA_b', '00000000000000bb')
                      ..message(4, PbWriter()..string(1, 'TR_v')..int64(2, 1)))
                ..message(1, _participant('PA_c', '00000000000000cc', state: 3))))
        .toBytes()) as SfuUpdate;
    expect(update.participants.first.tracks.single.type, SfuTrackType.video);
    expect(update.participants.last.disconnected, isTrue);

    final published = SfuResponse.decode(
        (PbWriter()..message(6, PbWriter()..string(1, 'mic')..message(2, PbWriter()..string(1, 'TR_a')))).toBytes());
    expect(published, isA<SfuTrackPublished>().having((p) => (p.cid, p.trackSid), 'ids', ('mic', 'TR_a')));
    expect(SfuResponse.decode((PbWriter()..string(16, 'new-token')).toBytes()),
        isA<SfuRefreshToken>().having((r) => r.token, 'token', 'new-token'));
    expect(SfuResponse.decode((PbWriter()..message(8, PbWriter()..boolean(1, true))).toBytes()),
        isA<SfuLeave>().having((l) => l.canReconnect, 'reconnect', true));
    expect(SfuResponse.decode((PbWriter()..message(10, PbWriter())).toBytes()), isA<SfuOther>());
  });

  test('the join URL: /rtc after the SFU\'s path, the token and protocol 16', () {
    final u = sfuJoinUrl('wss://sfu.example.com/lk/', 'T.K.N');
    expect(u.scheme, 'wss');
    expect(u.path, '/lk/rtc');
    expect(u.queryParameters, {'access_token': 'T.K.N', 'auto_subscribe': '1', 'protocol': '16', 'sdk': 'antenna'});
  });

  test('a connection waits for the join, passes the rest on, keeps the renewed token and leaves on close', () async {
    final sock = _Socket();
    Uri? opened;
    final connecting = SfuSignal.connect('wss://sfu.example.com', 'first', connect: (u) async {
      opened = u;
      return sock;
    });
    // Something before the join is not lost, and the join completes the connection
    sock.push(PbWriter()..message(1, PbWriter()..message(2, _participant('PA_me', '00000000000000aa'))));
    final s = await connecting;
    expect(opened!.queryParameters['access_token'], 'first');
    expect(s.join.participant.identity, '00000000000000aa');
    final got = <SfuResponse>[];
    s.responses.listen(got.add);
    sock
      ..push(PbWriter()..message(6, PbWriter()..string(1, 'mic')))
      ..push(PbWriter()..string(16, 'second'));
    await pumpEventQueue();
    expect(got.first, isA<SfuTrackPublished>());
    expect(s.token, 'second');
    s.trickle('{"candidate":"x"}', SfuTarget.publisher);
    await s.close();
    expect(sock.sent.last, SfuRequest.leave());
    expect(sock.closed, isTrue);
    s.offer('late');
    expect(sock.sent.last, SfuRequest.leave(), reason: 'nothing goes after close');
  });

  test("the SFU's offer right after the join waits for whoever listens later (none of it is lost)", () async {
    // LiveKit offers the subscriber connection, with its candidates, at once after the join (subscriber primary);
    // the engine listens only after it made its cryptor and two peer connections
    final sock = _Socket();
    final connecting = SfuSignal.connect('wss://sfu.example.com', 't', connect: (_) async => sock);
    sock
      ..push(PbWriter()..message(1, PbWriter()..message(2, _participant('PA_me', '00000000000000aa'))))
      ..push(PbWriter()..message(3, PbWriter()..string(1, 'offer')..string(2, 'v=0 subscriber')..int64(3, 7)))
      ..push(PbWriter()..message(4, PbWriter()..string(1, '{"candidate":"c"}')..int64(2, 1)));
    final s = await connecting;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final got = <SfuResponse>[];
    s.responses.listen(got.add);
    await pumpEventQueue();
    expect(got, [
      isA<SfuDescription>()
          .having((d) => d.target, 'target', SfuTarget.subscriber)
          .having((d) => d.sdp, 'sdp', 'v=0 subscriber')
          .having((d) => d.id, 'id', 7),
      isA<SfuTrickle>().having((t) => t.target, 'target', SfuTarget.subscriber),
    ]);
    await s.close();
  });

  test('no join in time: the connection gives up and closes', () async {
    final sock = _Socket();
    await expectLater(
        SfuSignal.connect('wss://sfu.example.com', 't',
            connect: (_) async => sock, timeout: const Duration(milliseconds: 50)),
        throwsA(isA<XProtocolException>()));
    expect(sock.closed, isTrue);
  });
}
