// SPDX-License-Identifier: AGPL-3.0-only

package main

// `bridge`: the SFU's signalling for a participant whose media runs elsewhere (the Mac's libwebrtc harness,
// tools/groupcall-rig): JSON lines on stdin and stdout, protobuf to the SFU. It carries descriptions, candidates,
// track announcements and participant updates; it never sees a key or a frame.
//
//	sfu-check bridge --url ws://127.0.0.1:7880 --token-file F
//
// Out: {"t":"join","sid","identity","others":[{"sid","identity"}]}, {"t":"offer","sdp","id"} (the subscriber
// connection), {"t":"answer","sdp"} (the publisher's), {"t":"trickle","target":0|1,"candidate"},
// {"t":"update","participants":[{"sid","identity","gone"}]}, {"t":"published","cid","sid"}, {"t":"closed"}.
// In: {"t":"offer","sdp"}, {"t":"answer","sdp","id"}, {"t":"trickle","target","candidate"}, {"t":"add_track","cid"},
// {"t":"leave"}.

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/livekit/protocol/livekit"
	"google.golang.org/protobuf/proto"
)

func runBridge(args []string) error {
	fs := flag.NewFlagSet("bridge", flag.ExitOnError)
	base := fs.String("url", "", "the SFU's ws:// base URL")
	tokenFile := fs.String("token-file", "", "the join token (a file)")
	_ = fs.Parse(args)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	u, err := url.Parse(strings.TrimRight(*base, "/") + "/rtc")
	if err != nil {
		return err
	}
	q := u.Query()
	q.Set("access_token", readToken(*tokenFile))
	q.Set("auto_subscribe", "1")
	q.Set("protocol", "16")
	q.Set("sdk", "objc")
	u.RawQuery = q.Encode()
	ws, _, err := websocket.Dial(ctx, u.String(), nil)
	if err != nil {
		return err
	}
	ws.SetReadLimit(1 << 20)
	var omu, wmu sync.Mutex
	emit := func(v map[string]any) {
		b, _ := json.Marshal(v)
		omu.Lock()
		os.Stdout.Write(append(b, '\n'))
		omu.Unlock()
	}
	send := func(r *livekit.SignalRequest) {
		b, err := proto.Marshal(r)
		if err != nil {
			return
		}
		wmu.Lock()
		_ = ws.Write(ctx, websocket.MessageBinary, b)
		wmu.Unlock()
	}
	people := func(ps []*livekit.ParticipantInfo) []map[string]any {
		var out []map[string]any
		for _, p := range ps {
			out = append(out, map[string]any{"sid": p.Sid, "identity": p.Identity,
				"gone": p.State == livekit.ParticipantInfo_DISCONNECTED})
		}
		return out
	}
	go func() {
		defer cancel()
		for {
			_, b, err := ws.Read(ctx)
			if err != nil {
				emit(map[string]any{"t": "closed"})
				return
			}
			r := &livekit.SignalResponse{}
			if proto.Unmarshal(b, r) != nil {
				continue
			}
			switch {
			case r.GetJoin() != nil:
				j := r.GetJoin()
				emit(map[string]any{"t": "join", "sid": j.Participant.GetSid(), "identity": j.Participant.GetIdentity(),
					"others": people(j.OtherParticipants)})
				if every := j.PingInterval; every > 0 {
					go func() {
						t := time.NewTicker(time.Duration(every) * time.Second)
						defer t.Stop()
						for {
							select {
							case <-t.C:
								send(&livekit.SignalRequest{Message: &livekit.SignalRequest_PingReq{
									PingReq: &livekit.Ping{Timestamp: time.Now().UnixMilli()}}})
							case <-ctx.Done():
								return
							}
						}
					}()
				}
			case r.GetOffer() != nil:
				emit(map[string]any{"t": "offer", "sdp": r.GetOffer().Sdp, "id": r.GetOffer().Id})
			case r.GetAnswer() != nil:
				emit(map[string]any{"t": "answer", "sdp": r.GetAnswer().Sdp})
			case r.GetTrickle() != nil:
				emit(map[string]any{"t": "trickle", "target": int(r.GetTrickle().Target), "candidate": r.GetTrickle().CandidateInit})
			case r.GetUpdate() != nil:
				emit(map[string]any{"t": "update", "participants": people(r.GetUpdate().Participants)})
			case r.GetTrackPublished() != nil:
				emit(map[string]any{"t": "published", "cid": r.GetTrackPublished().Cid, "sid": r.GetTrackPublished().GetTrack().GetSid()})
			case r.GetLeave() != nil:
				emit(map[string]any{"t": "closed"})
				return
			}
		}
	}()
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 1<<20), 1<<20)
	for in.Scan() {
		var m map[string]any
		if json.Unmarshal(in.Bytes(), &m) != nil {
			continue
		}
		str := func(k string) string { s, _ := m[k].(string); return s }
		num := func(k string) float64 { n, _ := m[k].(float64); return n }
		switch m["t"] {
		case "offer":
			send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Offer{Offer: &livekit.SessionDescription{Type: "offer", Sdp: str("sdp")}}})
		case "answer":
			send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Answer{Answer: &livekit.SessionDescription{
				Type: "answer", Sdp: str("sdp"), Id: uint32(num("id"))}}})
		case "trickle":
			send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Trickle{Trickle: &livekit.TrickleRequest{
				CandidateInit: str("candidate"), Target: livekit.SignalTarget(int32(num("target")))}}})
		case "add_track":
			send(&livekit.SignalRequest{Message: &livekit.SignalRequest_AddTrack{AddTrack: &livekit.AddTrackRequest{
				Cid: str("cid"), Name: str("cid"), Type: livekit.TrackType_VIDEO, Source: livekit.TrackSource_CAMERA,
				Encryption: livekit.Encryption_GCM, Width: 320, Height: 180}}})
		case "leave":
			send(&livekit.SignalRequest{Message: &livekit.SignalRequest_Leave{Leave: &livekit.LeaveRequest{}}})
			_ = ws.CloseNow()
			return nil
		}
	}
	_ = ws.CloseNow()
	return nil
}
