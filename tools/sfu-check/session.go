// SPDX-License-Identifier: AGPL-3.0-only

package main

// One participant's whole session with the SFU, as LiveKit has it: the signalling connection, the subscriber peer
// connection the SFU offers (everyone else's tracks) and the publisher peer connection this side offers (its own).
// The rules learned with `forward` hold here too: this side's candidates wait until its description has gone out, and
// each candidate goes to the connection its trickle names (TROUBLESHOOTING 2026-12-02).

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/livekit/protocol/livekit"
	"github.com/pion/webrtc/v4"
	"google.golang.org/protobuf/proto"
)

type leg struct {
	mu        sync.Mutex
	pc        *webrtc.PeerConnection
	target    livekit.SignalTarget
	described bool
	remoteSet bool
	own       []webrtc.ICECandidateInit
	early     []webrtc.ICECandidateInit
}

type sfuSession struct {
	ctx       context.Context
	ws        *websocket.Conn
	wmu       sync.Mutex
	api       *webrtc.API
	join      *livekit.JoinResponse
	pub, sub  *leg
	mu        sync.Mutex
	published map[string]chan string
	answers   chan *livekit.SessionDescription
	// Participants by the SFU's ID (PA_…) → the identity of their join token.
	identities map[string]string
	onUpdate   func()
	closed     chan struct{}
}

// dialSFU joins with token and makes the subscriber connection; onTrack gets every track the SFU forwards.
func dialSFU(ctx context.Context, base, token string, api *webrtc.API,
	onTrack func(*webrtc.TrackRemote, *webrtc.RTPReceiver)) (*sfuSession, error) {
	u, err := url.Parse(strings.TrimRight(base, "/") + "/rtc")
	if err != nil {
		return nil, err
	}
	q := u.Query()
	q.Set("access_token", token)
	q.Set("auto_subscribe", "1")
	q.Set("protocol", "16")
	q.Set("sdk", "go")
	u.RawQuery = q.Encode()
	ws, _, err := websocket.Dial(ctx, u.String(), nil)
	if err != nil {
		return nil, fmt.Errorf("signalling: %w", err)
	}
	ws.SetReadLimit(1 << 20)
	s := &sfuSession{ctx: ctx, ws: ws, api: api, published: map[string]chan string{},
		answers: make(chan *livekit.SessionDescription, 4), identities: map[string]string{}, closed: make(chan struct{})}
	// The join comes first
	for s.join == nil {
		_, b, err := ws.Read(ctx)
		if err != nil {
			return nil, fmt.Errorf("no join: %w", err)
		}
		r := &livekit.SignalResponse{}
		if proto.Unmarshal(b, r) == nil && r.GetJoin() != nil {
			s.join = r.GetJoin()
		}
	}
	for _, p := range s.join.OtherParticipants {
		s.identities[p.Sid] = p.Identity
	}
	s.sub = &leg{target: livekit.SignalTarget_SUBSCRIBER}
	s.pub = &leg{target: livekit.SignalTarget_PUBLISHER}
	if s.sub.pc, err = s.newPC(s.sub); err != nil {
		return nil, err
	}
	s.sub.pc.OnTrack(onTrack)
	go s.read()
	if every := s.join.PingInterval; every > 0 {
		go func() {
			t := time.NewTicker(time.Duration(every) * time.Second)
			defer t.Stop()
			for {
				select {
				case <-t.C:
					_ = s.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_PingReq{
						PingReq: &livekit.Ping{Timestamp: time.Now().UnixMilli()}}})
				case <-s.closed:
					return
				}
			}
		}()
	}
	return s, nil
}

// identity of the participant whose track has stream ID "<PA_…>|<TR_…>".
func (s *sfuSession) identity(streamID string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.identities[strings.SplitN(streamID, "|", 2)[0]]
}

func (s *sfuSession) send(r *livekit.SignalRequest) error {
	b, err := proto.Marshal(r)
	if err != nil {
		return err
	}
	s.wmu.Lock()
	defer s.wmu.Unlock()
	return s.ws.Write(s.ctx, websocket.MessageBinary, b)
}

func (s *sfuSession) newPC(l *leg) (*webrtc.PeerConnection, error) {
	pc, err := s.api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		return nil, err
	}
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		l.mu.Lock()
		if !l.described {
			l.own = append(l.own, c.ToJSON())
			l.mu.Unlock()
			return
		}
		l.mu.Unlock()
		s.trickle(l, c.ToJSON())
	})
	return pc, nil
}

func (s *sfuSession) trickle(l *leg, c webrtc.ICECandidateInit) {
	b, _ := json.Marshal(c)
	_ = s.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Trickle{
		Trickle: &livekit.TrickleRequest{CandidateInit: string(b), Target: l.target}}})
}

func (s *sfuSession) described(l *leg) {
	l.mu.Lock()
	l.described = true
	own := l.own
	l.own = nil
	l.mu.Unlock()
	for _, c := range own {
		s.trickle(l, c)
	}
}

func (s *sfuSession) remoteSet(l *leg) {
	l.mu.Lock()
	l.remoteSet = true
	early := l.early
	l.early = nil
	l.mu.Unlock()
	for _, c := range early {
		_ = l.pc.AddICECandidate(c)
	}
}

func (s *sfuSession) read() {
	defer close(s.closed)
	for {
		_, b, err := s.ws.Read(s.ctx)
		if err != nil {
			return
		}
		r := &livekit.SignalResponse{}
		if proto.Unmarshal(b, r) != nil {
			continue
		}
		switch {
		case r.GetTrickle() != nil:
			t := r.GetTrickle()
			l := s.pub
			if t.Target == livekit.SignalTarget_SUBSCRIBER {
				l = s.sub
			}
			var c webrtc.ICECandidateInit
			if json.Unmarshal([]byte(t.CandidateInit), &c) != nil {
				continue
			}
			l.mu.Lock()
			if l.pc == nil || !l.remoteSet {
				l.early = append(l.early, c)
				l.mu.Unlock()
				continue
			}
			l.mu.Unlock()
			_ = l.pc.AddICECandidate(c)
		case r.GetOffer() != nil:
			go s.answerOffer(r.GetOffer())
		case r.GetAnswer() != nil:
			s.answers <- r.GetAnswer()
		case r.GetTrackPublished() != nil:
			p := r.GetTrackPublished()
			s.mu.Lock()
			ch := s.published[p.Cid]
			s.mu.Unlock()
			if ch != nil {
				ch <- p.GetTrack().GetSid()
			}
		case r.GetUpdate() != nil:
			s.mu.Lock()
			for _, p := range r.GetUpdate().Participants {
				if p.State == livekit.ParticipantInfo_DISCONNECTED {
					delete(s.identities, p.Sid)
				} else {
					s.identities[p.Sid] = p.Identity
				}
			}
			f := s.onUpdate
			s.mu.Unlock()
			if f != nil {
				f()
			}
		case r.GetLeave() != nil:
			return
		}
	}
}

func (s *sfuSession) answerOffer(o *livekit.SessionDescription) {
	pc := s.sub.pc
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: o.Sdp}); err != nil {
		return
	}
	s.remoteSet(s.sub)
	a, err := pc.CreateAnswer(nil)
	if err != nil || pc.SetLocalDescription(a) != nil {
		return
	}
	_ = s.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Answer{
		Answer: &livekit.SessionDescription{Type: "answer", Sdp: a.SDP, Id: o.Id}}})
	s.described(s.sub)
}

// publish announces each track (marked end-to-end encrypted), then offers them on the publisher connection and waits
// until its media connects.
func (s *sfuSession) publish(tracks []webrtc.TrackLocal) error {
	for _, t := range tracks {
		kind := livekit.TrackType_VIDEO
		source := livekit.TrackSource_CAMERA
		if t.Kind() == webrtc.RTPCodecTypeAudio {
			kind, source = livekit.TrackType_AUDIO, livekit.TrackSource_MICROPHONE
		}
		ch := make(chan string, 1)
		s.mu.Lock()
		s.published[t.ID()] = ch
		s.mu.Unlock()
		if err := s.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_AddTrack{AddTrack: &livekit.AddTrackRequest{
			Cid: t.ID(), Name: t.ID(), Type: kind, Source: source, Encryption: livekit.Encryption_GCM,
			Width: 320, Height: 180}}}); err != nil {
			return err
		}
		select {
		case <-ch:
		case <-time.After(10 * time.Second):
			return errors.New("the track was not accepted")
		}
	}
	pc, err := s.newPC(s.pub)
	if err != nil {
		return err
	}
	s.pub.mu.Lock()
	s.pub.pc = pc
	s.pub.mu.Unlock()
	for _, t := range tracks {
		if _, err := pc.AddTransceiverFromTrack(t, webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionSendonly}); err != nil {
			return err
		}
	}
	connected := make(chan struct{})
	var once sync.Once
	pc.OnConnectionStateChange(func(st webrtc.PeerConnectionState) {
		if st == webrtc.PeerConnectionStateConnected {
			once.Do(func() { close(connected) })
		}
	})
	offer, err := pc.CreateOffer(nil)
	if err != nil || pc.SetLocalDescription(offer) != nil {
		return errors.New("no offer")
	}
	if err := s.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Offer{
		Offer: &livekit.SessionDescription{Type: "offer", Sdp: offer.SDP}}}); err != nil {
		return err
	}
	s.described(s.pub)
	select {
	case a := <-s.answers:
		if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: a.Sdp}); err != nil {
			return err
		}
		s.remoteSet(s.pub)
	case <-time.After(15 * time.Second):
		return errors.New("no answer")
	}
	select {
	case <-connected:
		return nil
	case <-time.After(20 * time.Second):
		return errors.New("the publisher's media did not connect")
	}
}

func (s *sfuSession) close() {
	_ = s.send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Leave{Leave: &livekit.LeaveRequest{}}})
	for _, l := range []*leg{s.pub, s.sub} {
		if l != nil && l.pc != nil {
			_ = l.pc.Close()
		}
	}
	_ = s.ws.CloseNow()
}
