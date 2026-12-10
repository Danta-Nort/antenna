// SPDX-License-Identifier: AGPL-3.0-only
// Group calls' frame encryption on Android (D-210 on the phones): the app's own `WebrtcGroupCallCrypto` with
// `groupCallKeyOptions()` on the Android build of the WebRTC SDK, over two peer connections in the app (no SFU, no
// network beyond the device): the camera's picture, sent under the sender's frame key, is seen only by a holder of that
// key; a receiver without the cryptor (what the SFU forwards, what a removed member gets) or with another key decodes
// nothing while the encrypted packets arrive; and before the sender's own key is in, nothing leaves in the clear (fail
// closed). Each case runs on its own pair, and the test reports every case before it fails.
//
// On an Android emulator or a phone (the camera; no microphone, no sound):
//   flutter build apk --debug --target-platform android-arm64 -t integration_test/group_crypto_live_test.dart
// then start the app; it prints `ANTENNA_LIVE: <case> …` lines and `ANTENNA_LIVE: done` when every case holds.
// Elsewhere the test is skipped.
@Tags(['live'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:antenna_desktop/host/group_call_crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:integration_test/integration_test.dart';

void _say(String line) => debugPrint('ANTENNA_LIVE: $line');

const _sender = 'alice';
const _index = 3;

Uint8List _key(int seed) => Uint8List.fromList(List.generate(16, (i) => (seed * 31 + i * 7) & 0xff));

/// What the receiving side of one pair saw of the video in [hold] once the path was up.
typedef _Seen = ({bool connected, int frames, int bytes});

Future<_Seen> _pair({
  required bool senderKey,
  required Uint8List? receiverKey,
  Duration hold = const Duration(seconds: 10),
}) async {
  final config = <String, Object?>{'iceServers': <Object?>[], 'sdpSemantics': 'unified-plan'};
  final a = await createPeerConnection(config);
  final b = await createPeerConnection(config);
  final send = await WebrtcGroupCallCrypto.create(_sender);
  final receive = receiverKey == null ? null : await WebrtcGroupCallCrypto.create('bob');
  MediaStream? camera;
  try {
    a.onIceCandidate = (c) => unawaited(b.addCandidate(c));
    b.onIceCandidate = (c) => unawaited(a.addCandidate(c));
    if (senderKey) {
      await send.setKey(_sender, _index, _key(1));
      await send.setSenderKeyIndex(_index);
    }
    if (receive != null) await receive.setKey(_sender, _index, receiverKey!);
    b.onTrack = (e) {
      final r = e.receiver;
      if (receive != null && r != null) unawaited(receive.protectReceiver(r, _sender));
    };
    camera = await navigator.mediaDevices.getUserMedia({
      'audio': false,
      'video': {'width': 320, 'height': 240, 'frameRate': 15},
    });
    final sender = await a.addTrack(camera.getVideoTracks().single, camera);
    // As the engine does: the sender's cryptor before the offer that carries its track
    await send.protectSender(sender);
    final offer = await a.createOffer();
    await a.setLocalDescription(offer);
    await b.setRemoteDescription(offer);
    final answer = await b.createAnswer();
    await b.setLocalDescription(answer);
    await a.setRemoteDescription(answer);

    var connected = false;
    for (var i = 0; i < 80 && !connected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      connected = b.connectionState == RTCPeerConnectionState.RTCPeerConnectionStateConnected;
    }
    await Future<void>.delayed(hold);
    var frames = 0, bytes = 0;
    for (final r in await b.getStats()) {
      if (r.type != 'inbound-rtp' || (r.values['kind'] ?? r.values['mediaType']) != 'video') continue;
      frames += (r.values['framesDecoded'] as num? ?? 0).toInt();
      bytes += (r.values['bytesReceived'] as num? ?? 0).toInt();
    }
    return (connected: connected, frames: frames, bytes: bytes);
  } finally {
    for (final t in camera?.getTracks() ?? const <MediaStreamTrack>[]) {
      await t.stop();
    }
    await camera?.dispose();
    await a.close();
    await b.close();
    await send.dispose();
    await receive?.dispose();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('group call frames on Android: only the key holder sees them, nothing leaves before the key',
      (t) async {
    final failed = <String>[];
    void check(String name, _Seen s, bool ok) {
      _say('$name ${ok ? 'ok' : 'FAILED'}: connected ${s.connected}, frames ${s.frames}, bytes ${s.bytes}');
      if (!ok) failed.add(name);
    }

    await t.runAsync(() async {
      // The pipeline works: the key holder decodes the picture
      final holder = await _pair(senderKey: true, receiverKey: _key(1));
      check('key-holder', holder, holder.connected && holder.frames >= 10);
      // What the SFU forwards: encrypted packets arrive, no picture decodes without the cryptor
      final none = await _pair(senderKey: true, receiverKey: null);
      check('no-cryptor', none, none.connected && none.bytes > 10000 && none.frames == 0);
      // A removed member's old key, or anyone else's: nothing decodes
      final wrong = await _pair(senderKey: true, receiverKey: _key(2));
      check('wrong-key', wrong, wrong.connected && wrong.bytes > 10000 && wrong.frames == 0);
      // Fail closed: the cryptor holds the camera's frames until the sender's own key is in
      final early = await _pair(senderKey: false, receiverKey: null);
      check('no-key-yet', early, early.connected && early.frames == 0);
    });
    expect(failed, isEmpty, reason: 'failed: ${failed.join(', ')}');
    _say('done');
  }, skip: !Platform.isAndroid);
}
