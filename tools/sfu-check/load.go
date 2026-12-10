// SPDX-License-Identifier: AGPL-3.0-only

package main

// `load`: what one group call costs the SFU. N participants join one room, each publishes a video track at a set
// bitrate and frame rate (VP8-shaped frames, encrypted as the app's are) and subscribes to everyone else; the SFU's
// CPU time (from /proc on Linux) and what each participant receives are measured over the run. The tokens are minted
// here from the SFU's own key and secret (the operator's view of the SFU, not a node's).
//
//	sfu-check load --url ws://127.0.0.1:7880 --key K --secret-file F --sfu-pid PID [--participants 4]
//	               [--kbps 1000] [--fps 30] [--seconds 60] [--calls 1]

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

func mintToken(key, secret, room, identity string, ttl time.Duration) string {
	b64 := base64.RawURLEncoding
	now := time.Now().Unix()
	claims, _ := json.Marshal(map[string]any{
		"iss": key, "sub": identity, "nbf": now - 60, "exp": now + int64(ttl.Seconds()),
		"video": map[string]any{"room": room, "roomJoin": true, "canPublish": true, "canSubscribe": true,
			"canPublishData": false, "canUpdateOwnMetadata": false, "canPublishSources": []string{"camera", "microphone"}},
	})
	in := b64.EncodeToString([]byte(`{"alg":"HS256","typ":"JWT"}`)) + "." + b64.EncodeToString(claims)
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(in))
	return in + "." + b64.EncodeToString(mac.Sum(nil))
}

// cpuSeconds is a process's user and system time, from /proc/<pid>/stat (Linux).
func cpuSeconds(pid int) (float64, error) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0, err
	}
	f := strings.Fields(string(b[strings.LastIndexByte(string(b), ')')+2:]))
	ut, _ := strconv.ParseFloat(f[11], 64)
	st, _ := strconv.ParseFloat(f[12], 64)
	return (ut + st) / 100, nil
}

func randomID(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func runLoad(args []string) error {
	fs := flag.NewFlagSet("load", flag.ExitOnError)
	base := fs.String("url", "", "the SFU's ws:// base URL")
	key := fs.String("key", "", "the SFU's API key")
	secretFile := fs.String("secret-file", "", "the SFU's API secret (a file)")
	pid := fs.Int("sfu-pid", 0, "the SFU's process, for its CPU time")
	n := fs.Int("participants", 4, "participants per call")
	calls := fs.Int("calls", 1, "calls at once")
	kbps := fs.Int("kbps", 1000, "each participant's video bitrate")
	fps := fs.Int("fps", 30, "frames per second")
	seconds := fs.Duration("seconds", 60*time.Second, "how long to measure, after everyone is in")
	_ = fs.Parse(args)
	secret := readToken(*secretFile)
	ctx, cancel := context.WithTimeout(context.Background(), *seconds+90*time.Second)
	defer cancel()
	var received atomic.Int64
	var sessions []*sfuSession
	var tracks []*webrtc.TrackLocalStaticSample
	joinStart := time.Now()
	for c := 0; c < *calls; c++ {
		room := randomID(16)
		for p := 0; p < *n; p++ {
			s, err := dialSFU(ctx, *base, mintToken(*key, secret, room, randomID(8), 15*time.Minute), loopbackAPI(),
				func(t *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
					for {
						pkt, _, err := t.ReadRTP()
						if err != nil {
							return
						}
						received.Add(int64(len(pkt.Payload) + 12))
					}
				})
			if err != nil {
				return err
			}
			sessions = append(sessions, s)
			tr, err := webrtc.NewTrackLocalStaticSample(webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeVP8},
				"camera-"+randomID(4), "load")
			if err != nil {
				return err
			}
			if err := s.publish([]webrtc.TrackLocal{tr}); err != nil {
				return err
			}
			tracks = append(tracks, tr)
		}
	}
	defer func() {
		for _, s := range sessions {
			s.close()
		}
	}()
	joined := time.Since(joinStart)
	aead, err := frameKey(make([]byte, 16))
	if err != nil {
		return err
	}
	frameBytes := *kbps * 1000 / 8 / *fps
	var sent atomic.Int64
	stop := make(chan struct{})
	var wg sync.WaitGroup
	for i, tr := range tracks {
		wg.Add(1)
		go func(i int, tr *webrtc.TrackLocalStaticSample) {
			defer wg.Done()
			t := time.NewTicker(time.Second / time.Duration(*fps))
			defer t.Stop()
			body := make([]byte, frameBytes)
			_, _ = rand.Read(body)
			for n := uint32(0); ; n++ {
				select {
				case <-stop:
					return
				case <-t.C:
				}
				// A key frame every 2 s, delta frames between, as an encoder sends them
				frame := append([]byte{}, body...)
				if n%uint32(2**fps) == 0 {
					copy(frame, []byte{0x10, 0x02, 0x00, 0x9d, 0x01, 0x2a, 0x40, 0x01, 0xb4, 0x00})
				} else {
					copy(frame, []byte{0x31, 0x02, 0x00})
				}
				sealed := sealFrame(aead, frame, uint32(i), n*3000, n, 0)
				if tr.WriteSample(media.Sample{Data: sealed, Duration: time.Second / time.Duration(*fps)}) == nil {
					sent.Add(int64(len(sealed)))
				}
			}
		}(i, tr)
	}
	// Let the bandwidth estimate settle, then measure
	time.Sleep(5 * time.Second)
	cpu0, _ := cpuSeconds(*pid)
	r0, s0 := received.Load(), sent.Load()
	t0 := time.Now()
	time.Sleep(*seconds)
	cpu1, _ := cpuSeconds(*pid)
	r1, s1 := received.Load(), sent.Load()
	el := time.Since(t0).Seconds()
	close(stop)
	wg.Wait()
	mbit := func(b int64) float64 { return float64(b) * 8 / el / 1e6 }
	fmt.Printf("calls %d × %d participants, video %d kbit/s at %d fps, joined in %.1f s\n", *calls, *n, *kbps, *fps, joined.Seconds())
	fmt.Printf("SFU CPU %.1f %% of one core; into the SFU %.2f Mbit/s, out of it %.2f Mbit/s (payload + RTP header)\n",
		(cpu1-cpu0)/el*100, mbit(s1-s0), mbit(r1-r0))
	expected := float64(*calls**n*(*n-1)) * float64(*kbps) / 1000
	fmt.Printf("expected out ≈ %.2f Mbit/s (%d subscriptions × %d kbit/s)\n", expected, *calls**n*(*n-1), *kbps)
	return nil
}
