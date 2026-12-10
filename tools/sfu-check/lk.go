// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/livekit/protocol/livekit"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
	"google.golang.org/protobuf/proto"
)

// participant is one side of the check: a LiveKit signalling connection and its peer connection (the publisher's
// for the one that sends, the subscriber's for the one that receives).
type participant struct {
	name string
	ws   *websocket.Conn
	ctx  context.Context
	api  *webrtc.API
	mu   sync.Mutex
	pc   *webrtc.PeerConnection
	// The SFU's peer connection this side uses: candidates for the other one are not ours.
	target livekit.SignalTarget
	// Candidates that came before the remote description.
	early []webrtc.ICECandidateInit
	// This side's candidates wait until its SDP has gone out: the SFU matches a candidate to the description by its
	// ICE username fragment and drops one that comes first.
	described bool
	own       []webrtc.ICECandidateInit
	resp      chan *livekit.SignalResponse
}

// loopbackAPI gathers host candidates on the loopback interface only: the check never leaves the machine.
func loopbackAPI() *webrtc.API {
	var se webrtc.SettingEngine
	se.SetIncludeLoopbackCandidate(true)
	se.SetInterfaceFilter(func(name string) bool { return name == "lo" || strings.HasPrefix(name, "lo0") })
	se.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	m := &webrtc.MediaEngine{}
	if err := m.RegisterDefaultCodecs(); err != nil {
		panic(err)
	}
	return webrtc.NewAPI(webrtc.WithSettingEngine(se), webrtc.WithMediaEngine(m))
}

func join(ctx context.Context, base, token, name string, target livekit.SignalTarget) (*participant, *livekit.JoinResponse, error) {
	u, err := url.Parse(strings.TrimRight(base, "/") + "/rtc")
	if err != nil {
		return nil, nil, err
	}
	q := u.Query()
	q.Set("access_token", token)
	q.Set("auto_subscribe", "1")
	q.Set("protocol", "16")
	q.Set("sdk", "go")
	u.RawQuery = q.Encode()
	ws, _, err := websocket.Dial(ctx, u.String(), nil)
	if err != nil {
		return nil, nil, fmt.Errorf("%s: signalling: %w", name, err)
	}
	ws.SetReadLimit(1 << 20)
	p := &participant{name: name, ws: ws, ctx: ctx, api: loopbackAPI(), target: target, resp: make(chan *livekit.SignalResponse, 64)}
	go p.read()
	for {
		select {
		case r := <-p.resp:
			if j := r.GetJoin(); j != nil {
				return p, j, nil
			}
		case <-ctx.Done():
			return nil, nil, fmt.Errorf("%s: no join response", name)
		}
	}
}

func (p *participant) read() {
	for {
		_, b, err := p.ws.Read(p.ctx)
		if err != nil {
			close(p.resp)
			return
		}
		r := &livekit.SignalResponse{}
		if proto.Unmarshal(b, r) != nil {
			continue
		}
		switch {
		case r.GetTrickle() != nil:
			p.trickle(r.GetTrickle())
		case r.GetOffer() != nil:
			// The SFU offers on its subscriber connection; the publishing side subscribes to nothing here
			if p.target == livekit.SignalTarget_SUBSCRIBER {
				go p.answerOffer(r.GetOffer())
			}
		default:
			p.resp <- r
		}
	}
}

func (p *participant) send(r *livekit.SignalRequest) error {
	b, err := proto.Marshal(r)
	if err != nil {
		return err
	}
	return p.ws.Write(p.ctx, websocket.MessageBinary, b)
}

func (p *participant) trickle(t *livekit.TrickleRequest) {
	if t.Target != p.target {
		debugf("%s: candidate for %s dropped", p.name, t.Target)
		return
	}
	var c webrtc.ICECandidateInit
	if json.Unmarshal([]byte(t.CandidateInit), &c) != nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.pc == nil || p.pc.RemoteDescription() == nil {
		p.early = append(p.early, c)
		return
	}
	if err := p.pc.AddICECandidate(c); err != nil {
		debugf("%s: candidate refused: %v", p.name, err)
	}
}

func (p *participant) flushEarly() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, c := range p.early {
		if err := p.pc.AddICECandidate(c); err != nil {
			debugf("%s: early candidate refused: %v", p.name, err)
		}
	}
	debugf("%s: %d early candidates", p.name, len(p.early))
	p.early = nil
}

func (p *participant) newPC(target livekit.SignalTarget) (*webrtc.PeerConnection, error) {
	pc, err := p.api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		return nil, err
	}
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		p.mu.Lock()
		if !p.described {
			p.own = append(p.own, c.ToJSON())
			p.mu.Unlock()
			return
		}
		p.mu.Unlock()
		p.sendCandidate(c.ToJSON())
	})
	p.mu.Lock()
	p.pc = pc
	p.mu.Unlock()
	return pc, nil
}

func (p *participant) sendCandidate(c webrtc.ICECandidateInit) {
	b, _ := json.Marshal(c)
	_ = p.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Trickle{
		Trickle: &livekit.TrickleRequest{CandidateInit: string(b), Target: p.target},
	}})
}

// sendDescription sends this side's SDP, then the candidates gathered meanwhile.
func (p *participant) sendDescription(r *livekit.SignalRequest) error {
	if err := p.send(r); err != nil {
		return err
	}
	p.mu.Lock()
	p.described = true
	own := p.own
	p.own = nil
	p.mu.Unlock()
	for _, c := range own {
		p.sendCandidate(c)
	}
	return nil
}

// answerOffer: the subscriber's side, where the SFU offers the tracks it forwards.
func (p *participant) answerOffer(o *livekit.SessionDescription) {
	// The SFU may offer before this side has made its peer connection
	var pc *webrtc.PeerConnection
	for i := 0; i < 100 && pc == nil; i++ {
		p.mu.Lock()
		pc = p.pc
		p.mu.Unlock()
		if pc == nil {
			time.Sleep(50 * time.Millisecond)
		}
	}
	if pc == nil {
		return
	}
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: o.Sdp}); err != nil {
		return
	}
	p.flushEarly()
	a, err := pc.CreateAnswer(nil)
	if err != nil || pc.SetLocalDescription(a) != nil {
		return
	}
	_ = p.sendDescription(&livekit.SignalRequest{Message: &livekit.SignalRequest_Answer{
		Answer: &livekit.SessionDescription{Type: "answer", Sdp: a.SDP, Id: o.Id},
	}})
}

type result struct {
	sent, received, identical, plaintext, decrypted int
}

func forward(base, pubToken, subToken string, frames int, timeout time.Duration, plain bool) (result, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	var r result

	// The subscriber first: it gets the SFU's offer when the track is published
	sub, _, err := join(ctx, base, subToken, "subscriber", livekit.SignalTarget_SUBSCRIBER)
	if err != nil {
		return r, err
	}
	defer sub.ws.CloseNow()
	spc, err := sub.newPC(livekit.SignalTarget_SUBSCRIBER)
	if err != nil {
		return r, err
	}
	var gotMu sync.Mutex
	var got [][]byte
	spc.OnTrack(func(t *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			pkt, _, err := t.ReadRTP()
			if err != nil {
				return
			}
			gotMu.Lock()
			got = append(got, append([]byte{}, pkt.Payload...))
			gotMu.Unlock()
		}
	})

	pub, _, err := join(ctx, base, pubToken, "publisher", livekit.SignalTarget_PUBLISHER)
	if err != nil {
		return r, err
	}
	defer pub.ws.CloseNow()
	if err := pub.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_AddTrack{AddTrack: &livekit.AddTrackRequest{
		Cid: "mic", Name: "mic", Type: livekit.TrackType_AUDIO, Source: livekit.TrackSource_MICROPHONE,
	}}}); err != nil {
		return r, err
	}
	if err := waitFor(ctx, pub, func(s *livekit.SignalResponse) bool { return s.GetTrackPublished() != nil }); err != nil {
		return r, fmt.Errorf("publisher: the track was not accepted: %w", err)
	}
	ppc, err := pub.newPC(livekit.SignalTarget_PUBLISHER)
	if err != nil {
		return r, err
	}
	track, err := webrtc.NewTrackLocalStaticRTP(webrtc.RTPCodecCapability{
		MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2,
	}, "mic", "mic")
	if err != nil {
		return r, err
	}
	if _, err := ppc.AddTransceiverFromTrack(track, webrtc.RTPTransceiverInit{
		Direction: webrtc.RTPTransceiverDirectionSendonly,
	}); err != nil {
		return r, err
	}
	connected := make(chan struct{})
	var once sync.Once
	ppc.OnICEConnectionStateChange(func(s webrtc.ICEConnectionState) { debugf("publisher ice %s", s) })
	ppc.OnConnectionStateChange(func(s webrtc.PeerConnectionState) {
		debugf("publisher %s", s)
		if s == webrtc.PeerConnectionStateConnected {
			once.Do(func() { close(connected) })
		}
	})
	offer, err := ppc.CreateOffer(nil)
	if err != nil || ppc.SetLocalDescription(offer) != nil {
		return r, errors.New("publisher: no offer")
	}
	if err := pub.sendDescription(&livekit.SignalRequest{Message: &livekit.SignalRequest_Offer{
		Offer: &livekit.SessionDescription{Type: "offer", Sdp: offer.SDP},
	}}); err != nil {
		return r, err
	}
	var answer *livekit.SessionDescription
	if err := waitFor(ctx, pub, func(s *livekit.SignalResponse) bool {
		answer = s.GetAnswer()
		return answer != nil
	}); err != nil {
		return r, fmt.Errorf("publisher: no answer: %w", err)
	}
	if err := ppc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: answer.Sdp}); err != nil {
		return r, err
	}
	pub.flushEarly()
	select {
	case <-connected:
	case <-ctx.Done():
		return r, errors.New("publisher: media did not connect")
	}

	const ssrc = 0x0a17e22a
	s, err := newSealer(3, ssrc)
	if err != nil {
		return r, err
	}
	sent := map[string]bool{}
	for i := 0; i < frames; i++ {
		ts := uint32(960 * i)
		payload := s.seal(uint32(i), ts)
		if plain {
			payload = s.plain(uint32(i))
		}
		sent[string(payload)] = true
		pkt := &rtp.Packet{
			Header:  rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: uint16(i), Timestamp: ts, SSRC: ssrc},
			Payload: payload,
		}
		if err := track.WriteRTP(pkt); err != nil {
			return r, err
		}
		r.sent++
		time.Sleep(20 * time.Millisecond)
	}
	// Let the last frames through
	time.Sleep(time.Second)
	gotMu.Lock()
	defer gotMu.Unlock()
	for _, g := range got {
		r.received++
		if sent[string(g)] {
			r.identical++
		}
		if bytes.Contains(g, marker) {
			r.plaintext++
		}
		if plain, err := s.open(g); err == nil && bytes.HasPrefix(plain, marker) {
			r.decrypted++
		}
	}
	return r, nil
}

func debugf(format string, a ...any) {
	if os.Getenv("SFU_CHECK_DEBUG") != "" {
		fmt.Fprintf(os.Stderr, format+"\n", a...)
	}
}

func waitFor(ctx context.Context, p *participant, f func(*livekit.SignalResponse) bool) error {
	for {
		select {
		case s, ok := <-p.resp:
			if !ok {
				return errors.New("the signalling connection closed")
			}
			if f(s) {
				return nil
			}
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}
