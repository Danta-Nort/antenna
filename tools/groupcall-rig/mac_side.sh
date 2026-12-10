#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# The Mac's side of the group call rig (rig.py runs it there as one job): a node of its own, paired with
# the rig's first node on the other computer, in the group, with the SFU set; then the node stops and mac_member opens
# the same folder with the core in its own process and takes part in the call through libwebrtc's frame cryptor.
# Steps are coordinated through files in RUN (written by rig.py over ssh): link, sas, gid, sfu-secret, go-member.
#   mac_side.sh <checkout> <run dir> <sfu port> <seconds> [no-cryptor]
set -euo pipefail
src="$1"
run="$2"
port="$3"
seconds="$4"
nc="${5:-}"
bin="$src/target/debug"
mkdir -p "$run"
cd "$run"
umask 077
log() { echo "$(date +%H:%M:%S) $*" >>"$run/side.log"; }
# rig.py leaves `cancel` when it ends early (this job may get its turn in the Mac's queue only after that)
wait_for() {
  for _ in $(seq 1 2400); do
    [ -e "$1" ] && return 0
    [ -e "$run/cancel" ] && { log "cancelled"; exit 1; }
    sleep 0.5
  done
  log "timeout waiting for $1"
  exit 1
}
[ -e "$run/cancel" ] && exit 1

head -c 18 /dev/urandom | base64 >pw
"$bin/antennad" --data-dir "$run/node" --links-dir "$run/links" --relay n0 --allow-auto-confirm >daemon.log 2>&1 &
daemon=$!
echo "$daemon" >daemon.pid
for _ in $(seq 1 100); do "$bin/antenna" --data-dir "$run/node" status >/dev/null 2>&1 && break; sleep 0.2; done
"$bin/antenna" --data-dir "$run/node" init --password-stdin <pw >/dev/null
"$bin/antenna" --data-dir "$run/node" login --password-stdin <pw >/dev/null
log "node up"
touch ready

# Pairing: the link from the other computer, then the code it shows
wait_for link
rm -f join.in
mkfifo join.in
"$bin/antenna" --data-dir "$run/node" --json join "$(cat link)" --trust 3 --label alice --connect-timeout 30s \
  --no-wait --password-stdin <join.in >join.out 2>&1 &
joiner=$!
exec 3>join.in
cat pw >&3
wait_for sas
cat sas >&3
exec 3>&-
wait "$joiner" || { log "join failed: $(tail -3 join.out)"; exit 1; }
log "paired"
touch paired

# The group: accept the invitation, set the SFU
wait_for gid
gid="$(cat gid)"
for _ in $(seq 1 240); do
  "$bin/antenna" --data-dir "$run/node" --json group list | grep -q '"status":"invited"' && break
  sleep 0.5
done
"$bin/antenna" --data-dir "$run/node" --json group accept "$gid" >/dev/null
wait_for sfu-secret
"$bin/antenna" --data-dir "$run/node" --json group call-server --url wss://sfu.example.com --key APIrig \
  --secret-file sfu-secret >/dev/null
log "in the group"
touch joined

# The node stops; the member opens its folder with the core in its own process
wait_for go-member
kill "$daemon"
for _ in $(seq 1 50); do kill -0 "$daemon" 2>/dev/null || break; sleep 0.2; done
log "member starts"
extra=()
[ "$nc" = no-cryptor ] && extra=(--negative-control-no-cryptor yes)
STILLBYTE_TEST_MUTED=1 "$src/rig/mac_member" --data-dir "$run/node" --links-dir "$run/links" --password-file pw \
  --group Rig --bridge "$src/rig/sfu-check" --sfu "ws://127.0.0.1:$port" --seconds "$seconds" --out "$run/mac.json" \
  ${extra[@]+"${extra[@]}"} >member.out 2>member.log || log "member exit $?"
log "member done"
touch done
