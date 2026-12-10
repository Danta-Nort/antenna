// SPDX-License-Identifier: AGPL-3.0-only

package main

// `member`: one participant of a real group call (D-210), with the Antenna core in this process (D-203). It unlocks a
// node that is already in the group, starts or joins the group's call through the core, connects to the SFU with the
// token its node minted, sends VP8 frames from a file with a marker after each (so a capture can be searched for the
// plaintext), every frame encrypted in the cryptor's layout under this join's key from the core, and receives and
// decrypts every other participant's frames with their keys from the core. It follows the group's epoch: a new epoch
// brings new keys for everyone, and its own frames switch to the new key at once. Optionally it removes a member
// mid-call. It writes what it saw as JSON.
//
//	sfu-check member --core libantenna_mobile.so --data-dir D --links-dir L --password-file F --group NAME \
//	                 --sfu ws://127.0.0.1:7880 (--start | --join) --ivf clip.ivf --name alice --seconds 45 \
//	                 [--remove MEMBER_ID_PREFIX --remove-at 25s] --out alice.json

import (
	"bytes"
	"context"
	"crypto/cipher"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/pion/rtp/codecs"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
	"github.com/pion/webrtc/v4/pkg/media/ivfreader"
	"github.com/pion/webrtc/v4/pkg/media/samplebuilder"
)

// markerPrefix starts every marker: a raw payload that contains it carries plaintext.
const markerPrefix = "antenna-plaintext-"

type callParticipant struct {
	sid, member string
	index       uint32
	ctx         uint64
	you         bool
}

// senderStats is what this member saw of one other participant.
type senderStats struct {
	Member         string      `json:"member"`
	Frames         int         `json:"frames"`
	Decrypted      int         `json:"decrypted"`
	Failed         int         `json:"failed"`
	NoTrailer      int         `json:"raw_without_cryptor_trailer"`
	NoTrailerLook  []string    `json:"raw_without_cryptor_trailer_look,omitempty"`
	SFUBlank       int         `json:"sfu_blank_frames"`
	Packets        int         `json:"rtp_packets"`
	PacketLook     []string    `json:"rtp_first_packets,omitempty"`
	ByIndex        map[int]int `json:"decrypted_by_key_index"`
	NoKey          int         `json:"no_key"`
	RawPlaintext   int         `json:"raw_plaintext"`
	SnippetInRaw   int         `json:"plaintext_snippet_in_raw"`
	WithMarker     int         `json:"decrypted_with_marker"`
	Codec          string      `json:"codec"`
	ValidH264      int         `json:"decrypted_valid_h264"`
	ValidVP8       int         `json:"decrypted_valid_vp8"`
	FirstOkMs      int64       `json:"first_ok_ms"`
	NewEpochOkMs   int64       `json:"first_ok_after_epoch_ms"`
	AfterLeftOk    int         `json:"decrypted_after_left"`
	AfterLeftTotal int         `json:"frames_after_left"`
	KeyIndices     []int       `json:"key_indices"`
}

type memberReport struct {
	Name      string                  `json:"name"`
	Identity  string                  `json:"identity"`
	Started   bool                    `json:"started"`
	JoinMs    int64                   `json:"join_ms"`
	Epochs    []uint64                `json:"epochs"`
	EpochAtMs []int64                 `json:"epoch_at_ms"`
	LeftAtMs  int64                   `json:"left_at_ms"`
	RemovedAt int64                   `json:"removed_at_ms"`
	Sent      int                     `json:"sent"`
	SentByIdx map[int]int             `json:"sent_by_key_index"`
	Senders   map[string]*senderStats `json:"senders"`
	Errors    []string                `json:"errors,omitempty"`
}

type member struct {
	core     coreAPI
	cc       *coreClient
	group    string
	groupID  string
	call     string
	t0       time.Time
	mu       sync.Mutex
	epoch    uint64
	identity string
	parts    map[string]callParticipant // by sid
	keys     map[string]cipher.AEAD     // "sid/keyIndex"
	sendKey  cipher.AEAD
	sendIdx  byte
	left     bool
	epochAt  time.Time
	plain    bool
	report   memberReport
}

func (m *member) ms(t time.Time) int64 { return t.Sub(m.t0).Milliseconds() }

func runMember(args []string) error {
	fs := flag.NewFlagSet("member", flag.ExitOnError)
	lib := fs.String("core", "", "libantenna_mobile (.so or .dylib)")
	dataDir := fs.String("data-dir", "", "the node's data folder (made by antennad, which must not run now)")
	linksDir := fs.String("links-dir", "", "the node's link folders")
	relay := fs.String("relay", "n0", "the node's relay")
	pwFile := fs.String("password-file", "", "the owner's password (a file)")
	group := fs.String("group", "", "the group's name")
	sfu := fs.String("sfu", "", "where this member reaches the call's SFU (ws://…), whatever URL the node has")
	start := fs.Bool("start", false, "start the call (otherwise join the running one)")
	ivf := fs.String("ivf", "", "VP8 frames to send (IVF)")
	name := fs.String("name", "member", "this member's name in the report and its marker")
	seconds := fs.Duration("seconds", 45*time.Second, "how long to stay")
	remove := fs.String("remove", "", "a member ID prefix to remove from the group mid-call")
	removeAt := fs.Duration("remove-at", 25*time.Second, "when to remove it, after joining")
	out := fs.String("out", "", "the report (JSON)")
	plain := fs.Bool("negative-control-plaintext", false, "send the frames unencrypted: the others' checks must fail")
	_ = fs.Parse(args)
	pw, err := os.ReadFile(*pwFile)
	if err != nil {
		return err
	}
	api, err := loadCore(*lib, *dataDir, *linksDir, *relay)
	if err != nil {
		return err
	}
	defer api.stop()
	cc, err := unlockAndLogin(api, strings.TrimSpace(string(pw)))
	if err != nil {
		return err
	}
	m := &member{core: api, cc: cc, group: *group, parts: map[string]callParticipant{}, keys: map[string]cipher.AEAD{},
		report: memberReport{Name: *name, Started: *start, Senders: map[string]*senderStats{}, SentByIdx: map[int]int{}}}
	m.plain = *plain
	err = m.run(*sfu, *start, *ivf, *name, *seconds, *remove, *removeAt)
	if err != nil {
		m.report.Errors = append(m.report.Errors, err.Error())
	}
	b, _ := json.MarshalIndent(m.report, "", "  ")
	if *out != "" {
		_ = os.WriteFile(*out, b, 0o600)
	} else {
		fmt.Println(string(b))
	}
	return err
}

func (m *member) run(sfu string, start bool, ivfPath, name string, seconds time.Duration, remove string,
	removeAt time.Duration) error {
	groups, err := m.cc.request(map[string]any{"cmd": "group_list"})
	if err != nil {
		return err
	}
	for _, g := range groups["groups"].([]any) {
		gm := g.(map[string]any)
		if gm["name"] == m.group {
			m.groupID = gm["group_id"].(string)
			m.epoch = uint64(gm["epoch"].(float64))
		}
	}
	if m.groupID == "" {
		return fmt.Errorf("no group %q on this node", m.group)
	}
	m.t0 = time.Now()
	var joined map[string]any
	if start {
		joined, err = m.cc.request(map[string]any{"cmd": "group_call_start", "group": m.groupID, "video": true})
	} else {
		for joined == nil && time.Since(m.t0) < 60*time.Second {
			calls, err := m.cc.request(map[string]any{"cmd": "group_calls", "group": m.groupID})
			if err != nil {
				return err
			}
			for _, c := range calls["calls"].([]any) {
				cm := c.(map[string]any)
				if cm["running"] == true {
					m.call = cm["call_id"].(string)
				}
			}
			if m.call != "" {
				joined, err = m.cc.request(map[string]any{"cmd": "group_call_join", "group": m.groupID, "call": m.call})
				if err != nil {
					return err
				}
				break
			}
			time.Sleep(300 * time.Millisecond)
		}
	}
	if err != nil {
		return err
	}
	if joined == nil {
		return errors.New("no call to join")
	}
	m.identity = joined["identity"].(string)
	m.report.Identity = m.identity
	call := joined["call"].(map[string]any)
	m.call = call["call_id"].(string)
	m.takeCall(call)
	if err := m.rekey(); err != nil {
		return err
	}
	m.report.Epochs = append(m.report.Epochs, m.epoch)
	m.report.EpochAtMs = append(m.report.EpochAtMs, 0)
	go m.events()

	ctx, cancel := context.WithTimeout(context.Background(), seconds+30*time.Second)
	defer cancel()
	sess, err := dialSFU(ctx, sfu, joined["token"].(string), loopbackAPI(), nil)
	if err != nil {
		return err
	}
	defer sess.close()
	sess.sub.pc.OnTrack(func(t *webrtc.TrackRemote, _ *webrtc.RTPReceiver) { m.receive(sess, t) })
	m.report.JoinMs = m.ms(time.Now())

	track, err := webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeVP8}, "camera-"+name, name)
	if err != nil {
		return err
	}
	if err := sess.publish([]webrtc.TrackLocal{track}); err != nil {
		return err
	}
	frames, err := readIVF(ivfPath)
	if err != nil {
		return err
	}
	var removeTimer <-chan time.Time
	if remove != "" {
		removeTimer = time.After(removeAt)
	}
	end := time.After(seconds)
	tick := time.NewTicker(time.Second / 30)
	defer tick.Stop()
	marker := []byte(markerPrefix + name + "-")
	var n uint32
	for {
		select {
		case <-end:
			_, _ = m.cc.request(map[string]any{"cmd": "group_call_leave", "group": m.groupID, "call": m.call})
			return nil
		case <-removeTimer:
			removeTimer = nil
			if _, err := m.cc.request(map[string]any{"cmd": "group_remove", "group": m.groupID, "member": remove}); err != nil {
				m.report.Errors = append(m.report.Errors, "remove: "+err.Error())
			}
			m.report.RemovedAt = m.ms(time.Now())
		case <-tick.C:
			f := frames[int(n)%len(frames)]
			plain := make([]byte, 0, len(f)+len(marker)+8)
			plain = append(plain, f...)
			plain = append(plain, marker...)
			plain = binary.BigEndian.AppendUint64(plain, uint64(n))
			m.mu.Lock()
			key, idx := m.sendKey, m.sendIdx
			m.mu.Unlock()
			if key == nil {
				continue
			}
			sealed := sealFrame(key, plain, 0x5eed0000|uint32(len(name)), n*3000, n, idx)
			if m.plain {
				sealed = plain
			}
			if err := track.WriteSample(media.Sample{Data: sealed, Duration: time.Second / 30}); err != nil {
				return err
			}
			m.mu.Lock()
			m.report.Sent++
			m.report.SentByIdx[int(idx)]++
			m.mu.Unlock()
			n++
		}
	}
}

func readIVF(path string) ([][]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	r, _, err := ivfreader.NewWith(f)
	if err != nil {
		return nil, err
	}
	var frames [][]byte
	for {
		fr, _, err := r.ParseNextFrame()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, err
		}
		frames = append(frames, fr)
	}
	if len(frames) == 0 {
		return nil, errors.New("no frames in the clip")
	}
	return frames, nil
}

// takeCall records the call's participants as the daemon lists them.
func (m *member) takeCall(call map[string]any) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, p := range call["participants"].([]any) {
		pm := p.(map[string]any)
		idx, ok := pm["index"].(float64)
		if !ok {
			continue
		}
		cp := callParticipant{sid: pm["sid"].(string), member: pm["member_id"].(string), index: uint32(idx),
			ctx: uint64(pm["ctx"].(float64)), you: pm["you"] == true}
		m.parts[cp.sid] = cp
	}
}

// rekey asks the core for every participant's key of the current epoch, and sends with its own at once.
func (m *member) rekey() error {
	m.mu.Lock()
	parts := make([]callParticipant, 0, len(m.parts))
	for _, p := range m.parts {
		parts = append(parts, p)
	}
	epoch := m.epoch
	m.mu.Unlock()
	idx := byte(epoch % 16)
	for _, p := range parts {
		material, err := m.core.groupCallKey(m.groupID, epoch, p.index, p.ctx)
		if err != nil {
			return err
		}
		aead, err := frameKey(material)
		for i := range material {
			material[i] = 0
		}
		if err != nil {
			return err
		}
		m.mu.Lock()
		m.keys[fmt.Sprintf("%s/%d", p.sid, idx)] = aead
		if p.you {
			m.sendKey, m.sendIdx = aead, idx
		}
		m.mu.Unlock()
	}
	return nil
}

func (m *member) events() {
	for ev := range m.cc.events {
		if ev["kind"] != "group" || ev["group_id"] != m.groupID {
			continue
		}
		switch ev["change"] {
		case "call":
			if c, ok := ev["call"].(map[string]any); ok && c["call_id"] == m.call {
				m.takeCall(c)
				if err := m.rekey(); err != nil && !m.isLeft() {
					m.mu.Lock()
					m.report.Errors = append(m.report.Errors, "rekey: "+err.Error())
					m.mu.Unlock()
				}
			}
		case "epoch":
			e, _ := ev["epoch"].(float64)
			m.mu.Lock()
			m.epoch = uint64(e)
			m.epochAt = time.Now()
			m.report.Epochs = append(m.report.Epochs, m.epoch)
			m.report.EpochAtMs = append(m.report.EpochAtMs, m.ms(m.epochAt))
			m.mu.Unlock()
			if calls, err := m.cc.request(map[string]any{"cmd": "group_calls", "group": m.groupID}); err == nil {
				for _, c := range calls["calls"].([]any) {
					if cm := c.(map[string]any); cm["call_id"] == m.call {
						m.mu.Lock()
						m.parts = map[string]callParticipant{}
						m.mu.Unlock()
						m.takeCall(cm)
					}
				}
			}
			if err := m.rekey(); err != nil {
				m.mu.Lock()
				m.report.Errors = append(m.report.Errors, "rekey: "+err.Error())
				m.mu.Unlock()
			}
		case "left":
			m.mu.Lock()
			m.left = true
			m.report.LeftAtMs = m.ms(time.Now())
			m.mu.Unlock()
		}
	}
}

func (m *member) isLeft() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.left
}

// receive takes one remote video track: frames rebuilt from RTP, checked raw for plaintext, decrypted.
func (m *member) receive(sess *sfuSession, t *webrtc.TrackRemote) {
	h264 := strings.EqualFold(t.Codec().MimeType, webrtc.MimeTypeH264)
	var sb *samplebuilder.SampleBuilder
	if h264 {
		sb = samplebuilder.New(256, &codecs.H264Packet{}, t.Codec().ClockRate)
	} else {
		sb = samplebuilder.New(256, &codecs.VP8Packet{}, t.Codec().ClockRate)
	}
	for {
		pkt, _, err := t.ReadRTP()
		if err != nil {
			return
		}
		m.packet(sess.identity(t.StreamID()), pkt.Marker, pkt.Payload)
		sb.Push(pkt)
		for s := sb.Pop(); s != nil; s = sb.Pop() {
			if h264 {
				m.frameH264(sess.identity(t.StreamID()), s.Data)
			} else {
				m.frame(sess.identity(t.StreamID()), s.Data)
			}
		}
	}
}

func (m *member) packet(sid string, marker bool, payload []byte) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if sid == "" {
		sid = "(unknown)"
	}
	st := m.report.Senders[sid]
	if st == nil {
		st = &senderStats{}
		m.report.Senders[sid] = st
	}
	st.Packets++
	if len(st.PacketLook) < 4 {
		st.PacketLook = append(st.PacketLook, fmt.Sprintf("m=%v %d bytes %x", marker, len(payload), payload[:min(10, len(payload))]))
	}
}

func (m *member) frame(sid string, raw []byte) {
	now := time.Now()
	m.mu.Lock()
	defer m.mu.Unlock()
	if sid == "" {
		sid = "(unknown)"
	}
	st := m.report.Senders[sid]
	if st == nil {
		st = &senderStats{}
		if p, ok := m.parts[sid]; ok {
			st.Member = p.member[:8]
		}
		m.report.Senders[sid] = st
	}
	st.Frames++
	if m.left {
		st.AfterLeftTotal++
	}
	if bytes.Contains(raw, []byte(markerPrefix)) {
		st.RawPlaintext++
	}
	idx, err := frameKeyIndex(raw)
	if err != nil && sfuBlank(raw) {
		// The SFU's own black 8x8 key frame (LiveKit primes a new subscription with a few): no participant's content
		st.SFUBlank++
		return
	}
	if err != nil {
		// Not the cryptor's layout at all: a frame that left its sender unencrypted
		st.NoTrailer++
		if len(st.NoTrailerLook) < 3 {
			st.NoTrailerLook = append(st.NoTrailerLook, fmt.Sprintf("%d bytes %x…%x", len(raw), raw[:min(12, len(raw))],
				raw[max(0, len(raw)-6):]))
		}
		return
	}
	if len(st.KeyIndices) == 0 || st.KeyIndices[len(st.KeyIndices)-1] != idx {
		st.KeyIndices = append(st.KeyIndices, idx)
	}
	key := m.keys[fmt.Sprintf("%s/%d", sid, idx)]
	if key == nil {
		st.NoKey++
		return
	}
	plain, err := openFrame(key, raw)
	if err != nil {
		st.Failed++
		return
	}
	st.Decrypted++
	if st.ByIndex == nil {
		st.ByIndex = map[int]int{}
	}
	st.ByIndex[idx]++
	if m.left {
		st.AfterLeftOk++
	}
	if st.FirstOkMs == 0 {
		st.FirstOkMs = m.ms(now)
	}
	if !m.epochAt.IsZero() && idx == int(m.epoch%16) && st.NewEpochOkMs == 0 {
		st.NewEpochOkMs = now.Sub(m.epochAt).Milliseconds()
	}
	if bytes.Contains(plain, []byte(markerPrefix)) {
		st.WithMarker++
	} else if validVP8(plain) {
		st.ValidVP8++
	}
	// A piece of the plaintext past the clear header must not be in what the SFU forwarded
	if h := vp8Clear(plain); len(plain) >= h+24 && bytes.Contains(raw, plain[h:h+24]) {
		st.SnippetInRaw++
	}
}

// frameH264 takes one H.264 frame (from libwebrtc's encoder through its cryptor): its key index and its body are
// under the RBSP escaping the cryptor applies after encrypting.
func (m *member) frameH264(sid string, raw []byte) {
	now := time.Now()
	m.mu.Lock()
	defer m.mu.Unlock()
	st := m.report.Senders[sid]
	if st == nil {
		st = &senderStats{}
		m.report.Senders[sid] = st
	}
	st.Codec = "h264"
	st.Frames++
	if m.left {
		st.AfterLeftTotal++
	}
	if bytes.Contains(raw, []byte(markerPrefix)) {
		st.RawPlaintext++
	}
	_, rest, err := splitH264(raw)
	if err != nil || len(rest) < 16+ivLen+2 || rest[len(rest)-2] != ivLen {
		st.NoTrailer++
		if len(st.NoTrailerLook) < 3 {
			st.NoTrailerLook = append(st.NoTrailerLook, fmt.Sprintf("%d bytes %x", len(raw), raw[:min(16, len(raw))]))
		}
		return
	}
	idx := int(rest[len(rest)-1])
	if len(st.KeyIndices) == 0 || st.KeyIndices[len(st.KeyIndices)-1] != idx {
		st.KeyIndices = append(st.KeyIndices, idx)
	}
	key := m.keys[fmt.Sprintf("%s/%d", sid, idx)]
	if key == nil {
		st.NoKey++
		return
	}
	plain, _, err := openH264Frame(key, raw)
	if err != nil {
		st.Failed++
		return
	}
	st.Decrypted++
	if st.ByIndex == nil {
		st.ByIndex = map[int]int{}
	}
	st.ByIndex[idx]++
	if m.left {
		st.AfterLeftOk++
	}
	if st.FirstOkMs == 0 {
		st.FirstOkMs = m.ms(now)
	}
	if !m.epochAt.IsZero() && idx == int(m.epoch%16) && st.NewEpochOkMs == 0 {
		st.NewEpochOkMs = now.Sub(m.epochAt).Milliseconds()
	}
	if h264Clear(plain) > 0 {
		st.ValidH264++
	}
	// A piece of the slice's body must not be in what the SFU forwarded
	if h := h264Clear(plain); len(plain) >= h+24 && bytes.Contains(raw, plain[h:h+24]) {
		st.SnippetInRaw++
	}
}

// sfuBlank: a VP8 key frame of 8x8 pixels, the blank frame LiveKit sends itself when a subscription starts.
func sfuBlank(f []byte) bool {
	return len(f) < 128 && len(f) >= 10 && f[0]&1 == 0 && bytes.Equal(f[3:6], []byte{0x9d, 0x01, 0x2a}) &&
		f[6] == 8 && f[7]&0x3f == 0 && f[8] == 8 && f[9]&0x3f == 0
}

// validVP8 checks a frame's tag (RFC 6386 §9.1): the first partition fits, and a key frame has its start code.
func validVP8(f []byte) bool {
	if len(f) < 3 {
		return false
	}
	tag := uint32(f[0]) | uint32(f[1])<<8 | uint32(f[2])<<16
	first := int(tag >> 5)
	if tag&1 == 0 && (len(f) < 10 || !bytes.Equal(f[3:6], []byte{0x9d, 0x01, 0x2a})) {
		return false
	}
	return first > 0 && first <= len(f)
}
