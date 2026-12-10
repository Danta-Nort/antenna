// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/binary"
	"errors"
)

// The plaintext every frame carries, so a capture can be searched for it.
var marker = []byte("antenna-plaintext-marker-")

const ivLen = 12

// sealer encrypts frames in the layout of libwebrtc's frame cryptor for an audio frame: the first byte (the Opus TOC)
// in the clear and authenticated as associated data, then AES-GCM ciphertext and tag, the IV, the IV's length and the
// key index. The IV is unique per frame (SSRC, timestamp, a counter), as the cryptor makes it.
type sealer struct {
	aead     cipher.AEAD
	keyIndex byte
	ssrc     uint32
}

func newSealer(keyIndex byte, ssrc uint32) (*sealer, error) {
	key := make([]byte, 16)
	if _, err := rand.Read(key); err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return &sealer{aead: aead, keyIndex: keyIndex, ssrc: ssrc}, nil
}

// plain is the frame before encryption: the marker, the frame's number, padding.
func (s *sealer) plain(n uint32) []byte {
	p := append(append([]byte{}, marker...), byte(n), byte(n>>8))
	return append(p, bytes.Repeat([]byte{0x55}, 40)...)
}

func (s *sealer) seal(n uint32, timestamp uint32) []byte {
	plain := s.plain(n)
	header := []byte{0xfc}
	iv := make([]byte, ivLen)
	binary.BigEndian.PutUint32(iv[0:], s.ssrc)
	binary.BigEndian.PutUint32(iv[4:], timestamp)
	binary.BigEndian.PutUint32(iv[8:], n)
	out := append([]byte{}, header...)
	out = s.aead.Seal(out, iv, plain, header)
	out = append(out, iv...)
	return append(out, ivLen, s.keyIndex)
}

func (s *sealer) open(frame []byte) ([]byte, error) {
	if len(frame) < 1+16+ivLen+2 || frame[len(frame)-2] != ivLen {
		return nil, errors.New("not a frame of this layout")
	}
	header := frame[:1]
	iv := frame[len(frame)-2-ivLen : len(frame)-2]
	ct := frame[1 : len(frame)-2-ivLen]
	return s.aead.Open(nil, iv, ct, header)
}
