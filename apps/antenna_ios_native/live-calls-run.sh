#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# A live 1:1 call both ways on the Mac, as one job: a fresh computer's node (antennad) with a headless
# WebRTC peer (tools/calls-check `peer`), and the app on the real core in a simulator (UITests/LiveCallsUITests.swift,
# through live-m1-sim.sh, which holds the simulator lock). The peer first answers the app's call (the app hangs up),
# then calls the app with an H.264 file as its camera (the app answers, the peer hangs up). Nothing is heard: the app
# runs muted with its microphone off, the peer sends the file's picture and silence.
#   ./live-calls-run.sh [build]            (through the Mac's job runner, if it has one)
# LIVE_RECORD=1: instead, a recording everyone agreed to (UITests/LiveRecordingUITests): the peer calls the app (voice)
# and calls-check `record` on the same node asks to record, stops after a while and, after the call, sends the prepared
# LIVE_RECORD_FILES/audio.m4a as the computer's side.
# LIVE_NODE_BIN: antennad, antenna and calls-check for this Mac; LIVE_VIDEO: the H.264 Annex B file. The report, the
# peer's JSON lines, the app's `antenna live:` lines and the screenshots go to build/live-calls-<time>/.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
export PATH="$HOME/.local/bin:$PATH"
bin="${LIVE_NODE_BIN:-$HOME/Projects/antenna-native-calls.noindex/bin}"
video="${LIVE_VIDEO:-$HOME/Projects/antenna-video.noindex/media/fourpeople_720p.h264}"
out="$here/build/live-calls-$(date -u +%m%d-%H%M)"
mkdir -p "$out"
say() { echo "live-calls $(date -u +%T): $*" | tee -a "$out/steps.log"; }

if [ "${1:-}" = "build" ]; then
  "$here/live-m1-sim.sh" build >"$out/build.log" 2>&1 || { say "build failed"; tail -30 "$out/build.log"; exit 1; }
  say "built"
fi

for v in ANTENNA_DATA_DIR X_DATA_DIR ANTENNA_SOCKET X_SOCKET ANTENNA_LINKS_DIR X_LINKS_DIR ANTENNA_AGENT_TOKEN \
  ANTENNA_AGENT_TOKEN_FILE X_AGENT_TOKEN; do unset "$v"; done
root="$(mktemp -d)"
node="$root/node"
pw="$root/pw"
umask 077
echo "password-of-the-computer-123" >"$pw"
pids=()
cleanup() {
  for p in "${pids[@]}"; do
    for c in $(pgrep -P "$p" 2>/dev/null); do kill "$c" >/dev/null 2>&1 || true; done
    kill "$p" >/dev/null 2>&1 || true
  done
  rm -rf "$root"
}
trap cleanup EXIT

ANTENNAD_LOG="warn,antenna_core=info,antennad=info" "$bin/antennad" --data-dir "$node" --links-dir "$root/links" \
  --relay n0 >/dev/null 2>"$out/antennad.log" &
pids+=($!)
for _ in $(seq 1 300); do [ -S "$node/antennad.sock" ] && break; sleep 0.1; done
cli() { "$bin/antenna" --data-dir "$node" --json "$@"; }
cli init --password-stdin <"$pw" >/dev/null
cli login --password-stdin <"$pw" >/dev/null
link="$(cli invite --detach --kind link --trust 3 --label phone --ttl 180m --password-stdin <"$pw" \
  | python3 -c 'import json,sys; print([json.loads(l) for l in sys.stdin if l.startswith("{")][-1]["link"])')"
[ -n "$link" ] || { say "no invite"; exit 1; }
say "node up, invite made"

# Calls go through a relay only (D-189): a local TURN server (calls-check `turn`, TURN REST tickets from a secret) as
# the computer's own relay, shared with the phone once it joined, so both sides mint tickets for it
port="${LIVE_TURN_PORT:-34781}"
openssl rand -hex 32 >"$root/turn.secret"
"$bin/calls-check" turn --secret-file "$root/turn.secret" --listen "127.0.0.1:$port" >"$out/turn.log" 2>&1 &
pids+=($!)
cli call-relay add local --url "turn:127.0.0.1:$port?transport=udp" --secret-file "$root/turn.secret" \
  >"$out/relay.json" 2>&1 || { say "the relay was not added: $(cat "$out/relay.json")"; exit 1; }
(
  # The owner session belongs to the process that logged in: this loop logs in on its own
  cli login --password-stdin <"$pw" >>"$out/relay.json" 2>&1
  for _ in $(seq 1 900); do
    if cli contacts 2>/dev/null | grep -q '"label": *"phone"'; then
      sleep 3
      cli call-relay share local phone >>"$out/relay.json" 2>&1 && echo "shared" >>"$out/relay.json"
      break
    fi
    sleep 2
  done
) &
pids+=($!)

if [ -n "${LIVE_RECORD:-}" ]; then
  # The computer's scripted participant of the recording follows the first answered call. Its held session ends when
  # the node locks (seen once as "locked: keystore was locked" at the start): it is started again, each time with the
  # time in its log, until a run of it gets past that
  (
    for i in 1 2 3 4 5; do
      echo "record run $i $(date -u +%T)" >>"$out/record.log"
      "$bin/calls-check" record --data-dir "$node" --password-file "$pw" --ask audio --ask-after 6s --stop-after 12s \
        --files "${LIVE_RECORD_FILES:-$(dirname "$bin")/rec-files}" --decide send --wait 30m \
        --json >"$out/record.json" 2>>"$out/record.log"
      grep -q '"error":"subscription ended: locked' "$out/record.json" || break
      echo "record run $i ended locked $(date -u +%T)" >>"$out/record.log"
      sleep 2
    done
  ) &
  pids+=($!)
  # The peer's voice call to the app, tried until the phone has joined and the call connects
  (
    for i in $(seq 1 40); do
      if "$bin/calls-check" peer --data-dir "$node" --password-file "$pw" --call phone --duration 45s \
        --connect-timeout 120s --other-muted --json >>"$out/peer-call.json" 2>>"$out/peer-call.log"; then
        echo "call $i connected" >>"$out/peer-call.log"
        break
      fi
      sleep 15
    done
  ) &
  pids+=($!)
  TEST_RUNNER_LIVE_RELAY="local|turn:127.0.0.1:$port?transport=udp|$(cat "$root/turn.secret")" \
  LIVE_TEST=LiveRecordingUITests LIVE_GRANT="microphone camera" "$here/live-m1-sim.sh" run "$link" 0 "$out" \
    >"$out/run.log" 2>&1
  rc=$?
  for _ in $(seq 1 30); do grep -q '"final"' "$out/record.json" 2>/dev/null && break; sleep 2; done
  say "UI test exit $rc: $(grep -a -E "Test Suite 'LiveRecordingUITests' (passed|failed)|\*\* TEST (SUCCEEDED|FAILED)" \
    "$out/run.log" | tail -1)"
  grep -a "antenna live: recording\|antenna live: call path\|antenna live: call ended" "$out/timing.log" \
    >"$out/app-recording.log" || true
  echo "== the computer's recording"; cat "$out/record.json" 2>/dev/null; tail -20 "$out/record.log" 2>/dev/null
  echo "== the app's recording lines"; cat "$out/app-recording.log"
  echo "live-calls done ($out)"
  exit $rc
fi

# 1. The peer answers the app's call; the app hangs up first (the peer would after 120 s)
"$bin/calls-check" peer --data-dir "$node" --password-file "$pw" --calls 1 --wait 30m --duration 120s --other-muted \
  --json >"$out/peer-answer.json" 2>"$out/peer-answer.log" &
answer=$!
pids+=($answer)

# 2. Once that call is over the peer calls the app with the file as its camera, until one call connects
(
  while kill -0 "$answer" 2>/dev/null; do sleep 2; done
  sleep 8
  for i in 1 2 3 4; do
    if "$bin/calls-check" peer --data-dir "$node" --password-file "$pw" --call phone --video --video-codec h264 \
      --video-file "$video" --duration 25s --connect-timeout 90s --other-muted --json \
      >>"$out/peer-call.json" 2>>"$out/peer-call.log"; then
      echo "call $i connected" >>"$out/peer-call.log"
      break
    fi
    sleep 10
  done
) &
pids+=($!)

# The phone gets the same relay as its own (the app's built-in relay, `-live-call-relay`), so it mints tickets
# without waiting for the share
TEST_RUNNER_LIVE_RELAY="local|turn:127.0.0.1:$port?transport=udp|$(cat "$root/turn.secret")" \
LIVE_TEST=LiveCallsUITests LIVE_GRANT="microphone camera" "$here/live-m1-sim.sh" run "$link" 0 "$out" \
  >"$out/run.log" 2>&1
rc=$?
sleep 5
say "UI test exit $rc: $(grep -a -E "Test Suite 'LiveCallsUITests' (passed|failed)|\*\* TEST (SUCCEEDED|FAILED)" \
  "$out/run.log" | tail -1)"
say "the app's steps: $(grep -a -o 'live-calls: [a-z ]*' "$out/run.log" | sort -u | tr '\n' ';')"
say "peer answering: $(grep -a -c . "$out/peer-answer.json" 2>/dev/null) report(s); calling: $(grep -a -c . \
  "$out/peer-call.json" 2>/dev/null) report(s)"
grep -a "antenna live: call" "$out/timing.log" | tail -40 >"$out/app-stats.log" || true
say "the app's last measurements: $(grep -a 'rx audio' "$out/app-stats.log" | tail -2 | sed 's/.*antenna live: //' \
  | tr '\n' '|')"
echo "== peer answering"; cat "$out/peer-answer.json" 2>/dev/null
echo "== peer calling"; cat "$out/peer-call.json" 2>/dev/null
echo "== the app's call lines"; cat "$out/app-stats.log"
echo "live-calls done ($out)"
exit $rc
