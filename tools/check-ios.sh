#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Type check of the core for the iPhone from Linux, without the Apple SDK (the iOS sibling of tools/check-darwin.sh):
#   tools/check-ios.sh [clippy|check]
# Checks antenna-core for aarch64-apple-ios (clippy -D warnings by default). The C dependencies are not built, their
# build scripts are replaced the way tools/darwin-check.toml does it, with the aarch64-apple-darwin values (the same CPU
# and data model, so the prebuilt aws-lc bindings fit); cc-rs wants `xcrun` for any iOS target, so a stand-in that
# names an empty SDK directory is put on PATH. Nothing can be built or linked this way: that is the job of the Mac
# (ios/build-core.sh). Requires: `rustup target add aarch64-apple-ios`.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-8}"
mode="${1:-clippy}"
case "$mode" in clippy|check) ;; *) echo "usage: $0 [clippy|check]" >&2; exit 2 ;; esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/sdk" "$root/target/darwin-check-include"
printf '%s\n' '/* stub for tools/check-ios.sh: for type checking only */' '#include <stddef.h>' \
  > "$root/target/darwin-check-include/stdlib.h"
cat > "$work/bin/xcrun" <<XCRUN
#!/bin/sh
for a in "\$@"; do case "\$a" in --show-sdk-path) echo "$work/sdk"; exit 0;; --show-sdk-version) echo 18.0; exit 0;; esac; done
exec "\$@"
XCRUN
chmod +x "$work/bin/xcrun"
sed -n '/^\[target.aarch64-apple-darwin/,/^\[target.x86/p' tools/darwin-check.toml | sed '$d' \
  | sed 's/aarch64-apple-darwin/aarch64-apple-ios/' > "$work/ios.toml"
export PATH="$work/bin:$PATH" CC_aarch64_apple_ios=clang
export CFLAGS_aarch64_apple_ios="-ffreestanding -isystem $root/target/darwin-check-include"

# libsqlite3-sys takes its bindings from OUT_DIR and its build script is replaced: the first run says where, then the
# prebuilt (bundled) ones are put there
args=("$mode" -p antenna-core --target aarch64-apple-ios --locked --features blake3/pure --config "$work/ios.toml")
[ "$mode" = clippy ] && args+=(-- -D warnings)
log="$work/log"
if nice -n 10 cargo "${args[@]}" 2>"$log"; then echo "OK: $mode aarch64-apple-ios"; exit 0; fi
want="$( (grep -o "couldn't find file \`[^\`]*libsqlite3-sys-[^\`]*/out/bindgen.rs\`" "$log" || true) | head -n 1 | sed "s/^couldn't find file \`//; s/\`\$//")"
bindings="$(find "$HOME/.cargo/registry/src" -path '*/libsqlite3-sys-0.38.2/sqlcipher/bindgen_bundled_version.rs' | head -n 1)"
if [ -n "$want" ] && [ -n "$bindings" ]; then
  mkdir -p "$(dirname "$want")"; cp "$bindings" "$want"
  nice -n 10 cargo "${args[@]}"
  echo "OK: $mode aarch64-apple-ios"; exit 0
fi
cat "$log" >&2; exit 1
