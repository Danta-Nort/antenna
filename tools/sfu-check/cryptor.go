// SPDX-License-Identifier: AGPL-3.0-only

package main

// A test model of the WebRTC SDK's frame cryptor (D-210), so this tool can take part in a call with the app's real
// cryptor: the same key derivation (the cryptor runs each participant's key material, the SFrame key of D-202, through
// HKDF-SHA256 with the key provider's salt and 128 zero bytes of info to an AES-128 key) and the same frame layout
// (the codec's clear header as associated data, AES-GCM ciphertext and tag, the 12-byte IV, its length, the key
// index). The primitives are Go's standard AES-GCM and HKDF; nothing here is a cipher of ours. It is not the product's
// code: the product's frames are libwebrtc's.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/binary"
	"errors"
)

// The key provider's salt in the app (lib/host/group_call_crypto.dart, groupCallKeyOptions).
const cryptorSalt = "antenna/sframe/0 libwebrtc"

// frameKey derives the cryptor's AES-128 key from a participant's key material.
func frameKey(material []byte) (cipher.AEAD, error) {
	key, err := hkdf.Key(sha256.New, material, []byte(cryptorSalt), string(make([]byte, 128)), 16)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

// vp8Clear is how many bytes of a VP8 frame stay in the clear: the cryptor keeps a key frame's 10-byte header and a
// delta frame's 3-byte tag (bit 0 of the first byte is 0 on a key frame).
func vp8Clear(frame []byte) int {
	if len(frame) > 0 && frame[0]&1 == 0 {
		return 10
	}
	return 3
}

// sealFrame encrypts one VP8 frame as the cryptor does: header ‖ AES-GCM(body, aad = header) ‖ IV ‖ 12 ‖ keyIndex.
func sealFrame(aead cipher.AEAD, frame []byte, ssrc, timestamp, counter uint32, keyIndex byte) []byte {
	n := vp8Clear(frame)
	if n > len(frame) {
		n = len(frame)
	}
	header := frame[:n]
	iv := make([]byte, ivLen)
	binary.BigEndian.PutUint32(iv[0:], ssrc)
	binary.BigEndian.PutUint32(iv[4:], timestamp)
	binary.BigEndian.PutUint32(iv[8:], counter)
	out := append([]byte{}, header...)
	out = aead.Seal(out, iv, frame[n:], header)
	out = append(out, iv...)
	return append(out, ivLen, keyIndex)
}

// frameKeyIndex reads the key index from an encrypted frame's trailer.
func frameKeyIndex(frame []byte) (int, error) {
	if len(frame) < 3+16+ivLen+2 || frame[len(frame)-2] != ivLen {
		return 0, errors.New("not a frame of the cryptor's layout")
	}
	return int(frame[len(frame)-1]), nil
}

// openFrame decrypts one VP8 frame of the cryptor's layout; it returns the whole plaintext frame (header included).
func openFrame(aead cipher.AEAD, frame []byte) ([]byte, error) {
	if _, err := frameKeyIndex(frame); err != nil {
		return nil, err
	}
	n := vp8Clear(frame)
	header := frame[:n]
	iv := frame[len(frame)-2-ivLen : len(frame)-2]
	body, err := aead.Open(nil, iv, frame[n:len(frame)-2-ivLen], header)
	if err != nil {
		return nil, err
	}
	return append(append([]byte{}, header...), body...), nil
}

// h264Clear is how many bytes of an H.264 frame (Annex B) stay in the clear: up to and including the first two bytes
// of its first slice (NAL type 1 or 5), the start codes and parameter sets before it included. 0 when there is none.
func h264Clear(frame []byte) int {
	for i := 0; i+3 < len(frame); i++ {
		if frame[i] != 0 || frame[i+1] != 0 {
			continue
		}
		start := -1
		if frame[i+2] == 1 {
			start = i + 3
		} else if frame[i+2] == 0 && i+4 < len(frame) && frame[i+3] == 1 {
			start = i + 4
		}
		if start < 0 || start >= len(frame) {
			continue
		}
		if t := frame[start] & 0x1f; t == 1 || t == 5 {
			return start + 2
		}
		i = start - 1
	}
	return 0
}

// rbspUnescape removes the emulation-prevention bytes the cryptor wrote after encrypting an H.264 frame (it escapes
// everything after the clear header, so the ciphertext cannot fake a start code).
func rbspUnescape(b []byte) []byte {
	out := make([]byte, 0, len(b))
	zeros := 0
	for _, c := range b {
		if zeros >= 2 && c == 3 {
			zeros = 0
			continue
		}
		out = append(out, c)
		if c == 0 {
			zeros++
		} else {
			zeros = 0
		}
	}
	return out
}

// splitH264 returns an encrypted H.264 frame's clear header and its unescaped rest (ciphertext, tag, IV, trailer).
func splitH264(frame []byte) ([]byte, []byte, error) {
	n := h264Clear(frame)
	if n == 0 {
		return nil, nil, errors.New("no slice in the frame")
	}
	return frame[:n], rbspUnescape(frame[n:]), nil
}

// openH264Frame decrypts an H.264 frame of the cryptor's layout; it returns the plaintext frame.
func openH264Frame(aead cipher.AEAD, frame []byte) ([]byte, int, error) {
	header, rest, err := splitH264(frame)
	if err != nil {
		return nil, 0, err
	}
	if len(rest) < 16+ivLen+2 || rest[len(rest)-2] != ivLen {
		return nil, 0, errors.New("not a frame of the cryptor's layout")
	}
	idx := int(rest[len(rest)-1])
	iv := rest[len(rest)-2-ivLen : len(rest)-2]
	body, err := aead.Open(nil, iv, rest[:len(rest)-2-ivLen], header)
	if err != nil {
		return nil, idx, err
	}
	return append(append([]byte{}, header...), body...), idx, nil
}
