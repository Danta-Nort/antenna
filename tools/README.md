<!-- SPDX-License-Identifier: AGPL-3.0-only -->
# Tools

Checks and generators used by contributors, CI and the release scripts. Each file starts with its usage.

| Tool | What it does |
| --- | --- |
| `check-darwin.sh` | Type check of the Rust code for macOS from Linux, without a Mac (with `darwin-check.toml`) |
| `check-windows.sh` | Type check of the Rust code for Windows (MSVC) from Linux (with `windows-check.toml`) |
| `mcp_smoke.py` | A live MCP round trip against built `antennad` and `antenna` binaries |
| `media-negative-controls.py` | Takes out each rule of the photo and video check (D-159) in turn and expects its test to fail |
| `claude-canary.sh` | Code mode's wake against the real Claude Code on this computer; says when a Claude Code update breaks it |
| `fake-llama-server.py` | A stand-in for llama.cpp's `llama-server` in the tests of local models |
| `guide_check.py` | Checks `docs/guide/` against the window it documents and its screenshots (`guide_check_test.py`: its negative controls) |
| `guide_shots.py` | Copies the golden frames the guide uses from `docs/design/screens/` into `docs/guide/img/` |
| `readme_tour.py` | Builds the README's animated tour from the window's golden frames |
| `avatars.py` | Turns the drawn profile picture sets into the window's assets (`avatars_test.py`: its tests) |
| `watchlist_check.py` | The weekly check of the technologies listed in `docs/WATCHLIST.md` |
| `calls-check/` | A Go program that checks the call path through an Antenna relay from the network it runs on: TLS on 443, TURN allocations, an echo, and a real WebRTC call between two machines with loss and RTT (`docs/proposals/CALLS.md` §7) |
| `sfu-check/` | A Go program that joins a group call's SFU (LiveKit) twice with join tokens from Antenna nodes, publishes pre-encrypted frames and checks the SFU forwards them unchanged and never with the plaintext (D-210) |
| `groupcall-rig/` | A real group call of three members on two computers, one with libwebrtc's frame cryptor (rig.py drives both; `--no-mac` keeps it on Linux) |
| `recording-compose-check.sh` | On a Mac: composes two made sides of a call recording with a known flash and click and measures the result (alignment to a frame, layout, 1920×1080, 48 kHz stereo), with a negative control (D-176) |
| `video-bench/` | On a Mac: two WebRTC peers in one process with the SDK's VideoToolbox encoders (as shipped, or with other settings) over a shaped link; resolution, frame rate, QP, freezes and blockiness per second, and the received picture (`docs/research/facetime-video.md`) |
