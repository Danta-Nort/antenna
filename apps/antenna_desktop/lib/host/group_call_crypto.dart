// SPDX-License-Identifier: AGPL-3.0-only
// Frame encryption of a group call through the WebRTC SDK's frame cryptor (D-210; experimental; the phone only).
//
// The pinned WebRTC SDK (150.7871.04) carries libwebrtc's frame cryptor: AES-GCM over each encoded frame, BoringSSL's,
// reached through flutter_webrtc's FrameCryptor API. Nothing cryptographic is ours: the keys are the group's SFrame
// keys of the epoch (D-202), one per participant's KID, given in process by the core (D-203); the cryptor runs each
// through HKDF-SHA256 with a fixed salt to its AES key and frames them in its own layout (D-210 says what the SFU sees).
//
// Two rules keep plaintext from ever leaving: a sender's cryptor is made and enabled before its track is negotiated
// (a cryptor that is not enabled passes frames through unencrypted), and the key provider discards frames while it
// has no key (`discardFrameWhenCryptorNotReady`). Frames that do not authenticate are dropped on the receiving side.
// No magic-bytes bypass is set, no ratchet: the keys change only with the epoch.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../state/group_call_keys.dart';

/// The key provider's options for group calls: per-participant keys, 16 indices (an epoch's low 4 bits), HKDF.
KeyProviderOptions groupCallKeyOptions() => KeyProviderOptions(
      sharedKey: false,
      // The HKDF salt the cryptor derives its AES key with from each SFrame key (a label, not a secret)
      ratchetSalt: Uint8List.fromList(utf8.encode('antenna/sframe/0 libwebrtc')),
      // No ratchet: a key changes only with the group's epoch
      ratchetWindowSize: 0,
      failureTolerance: -1,
      keyRingSize: 16,
      discardFrameWhenCryptorNotReady: true,
      keyDerivationAlgorithm: KeyDerivationAlgorithm.kHKDF,
    );

/// The frame cryptors of one group call: one key provider, a cryptor per sender and per receiver.
final class WebrtcGroupCallCrypto implements FrameKeySink {
  WebrtcGroupCallCrypto._(this._provider, this.ownIdentity);

  /// A key provider for a call where this device joined as [ownIdentity] (its SFU identity).
  static Future<WebrtcGroupCallCrypto> create(String ownIdentity) async {
    final p = await frameCryptorFactory.createDefaultKeyProvider(groupCallKeyOptions());
    return WebrtcGroupCallCrypto._(p, ownIdentity);
  }

  final KeyProvider _provider;
  final String ownIdentity;
  final List<FrameCryptor> _senders = [];
  final List<FrameCryptor> _receivers = [];
  int _senderIndex = 0;

  /// Encrypts what [sender] sends under this device's own key. Call it before the offer that carries the track.
  Future<void> protectSender(RTCRtpSender sender) async {
    final c = await frameCryptorFactory.createFrameCryptorForRtpSender(
      participantId: ownIdentity,
      sender: sender,
      algorithm: Algorithm.kAesGcm,
      keyProvider: _provider,
    );
    await c.setKeyIndex(_senderIndex);
    await c.setEnabled(true);
    _senders.add(c);
  }

  /// Decrypts what [receiver] gets from the participant whose SFU identity is [identity].
  Future<void> protectReceiver(RTCRtpReceiver receiver, String identity) async {
    final c = await frameCryptorFactory.createFrameCryptorForRtpReceiver(
      participantId: identity,
      receiver: receiver,
      algorithm: Algorithm.kAesGcm,
      keyProvider: _provider,
    );
    await c.setEnabled(true);
    _receivers.add(c);
  }

  @override
  Future<void> setKey(String participantId, int keyIndex, Uint8List key) async {
    await _provider.setKey(participantId: participantId, index: keyIndex, key: key);
  }

  @override
  Future<void> setSenderKeyIndex(int keyIndex) async {
    _senderIndex = keyIndex;
    for (final c in _senders) {
      await c.setKeyIndex(keyIndex);
    }
  }

  Future<void> dispose() async {
    for (final c in [..._senders, ..._receivers]) {
      await c.dispose();
    }
    _senders.clear();
    _receivers.clear();
    await _provider.dispose();
  }
}
