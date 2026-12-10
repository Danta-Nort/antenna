// SPDX-License-Identifier: AGPL-3.0-only

// Command sfu-check checks the SFU of Antenna's group calls (LiveKit server, D-210) the way a group call uses it: two
// participants join one room with join tokens an Antenna node minted (`antenna group call-start`, `call-join`), one
// publishes an audio track whose every frame is already encrypted end to end, the other subscribes, and the check
// compares what the SFU forwarded with what was sent.
//
//	sfu-check forward --url ws://127.0.0.1:7880 --pub-token-file A --sub-token-file B [--frames 100]
//	                  [--negative-control-plaintext]
//
// What it proves: the SFU forwards each frame's bytes unchanged and needs no key for them; the payloads it handles
// never contain the plaintext; the subscriber with the key reads the plaintext back. The frames are laid out like the
// frames of libwebrtc's frame cryptor in the app (D-210: one clear byte of an audio frame, AES-GCM ciphertext and tag,
// the 12-byte IV, its length and the key index), sealed here with Go's standard AES-GCM under a random key: the
// SFU sees the same kind of bytes a phone sends. The phone's own frames are checked on the device (FAMILY F8).
//
// More modes, each described in its file: `member` (member.go: a real participant with the core in its process),
// `bridge` (bridge.go: the signalling for the Mac's libwebrtc participant), `load` (load.go: what a call costs the
// SFU).
//
// It is a test tool, not part of the product.
package main

import (
	"flag"
	"fmt"
	"os"
	"strings"
	"time"
)

func usage() {
	fmt.Fprintln(os.Stderr, "usage: sfu-check forward|member|bridge|load … (see the comment at the top of each file)")
	os.Exit(2)
}

func readToken(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		fmt.Fprintf(os.Stderr, "sfu-check: the token file: %v\n", err)
		os.Exit(2)
	}
	return strings.TrimSpace(string(b))
}

func main() {
	if len(os.Args) >= 2 {
		var run func([]string) error
		switch os.Args[1] {
		case "member":
			run = runMember
		case "bridge":
			run = runBridge
		case "load":
			run = runLoad
		}
		if run != nil {
			if err := run(os.Args[2:]); err != nil {
				fmt.Fprintf(os.Stderr, "sfu-check %s: %v\n", os.Args[1], err)
				os.Exit(1)
			}
			return
		}
	}
	if len(os.Args) < 2 || os.Args[1] != "forward" {
		usage()
	}
	fs := flag.NewFlagSet("forward", flag.ExitOnError)
	url := fs.String("url", "", "the SFU's ws:// or wss:// base URL")
	pubFile := fs.String("pub-token-file", "", "the publisher's join token (a file: tokens never go on a command line)")
	subFile := fs.String("sub-token-file", "", "the subscriber's join token")
	frames := fs.Int("frames", 100, "frames to send")
	timeout := fs.Duration("timeout", 30*time.Second, "give up after")
	plain := fs.Bool("negative-control-plaintext", false, "send the frames unencrypted: the check must fail")
	_ = fs.Parse(os.Args[2:])
	if *url == "" || *pubFile == "" || *subFile == "" || *frames < 1 {
		usage()
	}
	r, err := forward(*url, readToken(*pubFile), readToken(*subFile), *frames, *timeout, *plain)
	if err != nil {
		fmt.Fprintf(os.Stderr, "sfu-check: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("sent %d, forwarded %d, identical %d, with the plaintext %d, decrypted %d\n",
		r.sent, r.received, r.identical, r.plaintext, r.decrypted)
	if r.received == 0 || r.identical != r.received || r.decrypted != r.received || r.plaintext != 0 {
		fmt.Println("FAIL")
		os.Exit(1)
	}
	fmt.Println("PASS")
}
