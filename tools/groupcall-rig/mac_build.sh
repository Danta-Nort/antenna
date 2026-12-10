#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# The group call rig's builds on the Mac (one job, no window): the debug core (its
# dylib), daemon and CLI, and mac_member against the macOS WebRTC.framework of the pinned WebRTC SDK in <checkout>/rig.
#   tools/groupcall-rig/mac_build.sh <checkout>
set -euo pipefail
cd "${1:?the checkout}"
# A target copied from another checkout is newer than synced sources (rsync keeps their times): make cargo see them
find crates -name "*.rs" -exec touch {} +
export PATH=$HOME/.cargo/bin:/opt/homebrew/bin:$PATH CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-6} CARGO_PROFILE_DEV_DEBUG=0
cargo build -p antennad -p antenna-cli -p antenna-mobile
fw=$PWD/rig
clang -fobjc-arc -fmodules -O1 -Wall -Wno-unused-variable -Wno-arc-retain-cycles -F "$fw" -framework WebRTC -framework Foundation \
  -framework CoreVideo -L target/debug -lantenna_mobile -Wl,-rpath,"$fw" -Wl,-rpath,"$PWD/target/debug" \
  tools/groupcall-rig/mac_member.m -o rig/mac_member
echo BUILD-DONE
