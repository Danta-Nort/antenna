#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Builds the embedded core (crates/antenna-mobile, D-152) as the static library the iOS app links
# (ios/Runner/Core.xcconfig): the simulator and the device, release. Run on a Mac with Xcode and
# `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`, before `flutter build ios` or `flutter run`.
#   apps/antenna_desktop/ios/build-core.sh [aarch64-apple-ios-sim|aarch64-apple-ios]…
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
targets=("$@")
[ ${#targets[@]} -gt 0 ] || targets=(aarch64-apple-ios-sim aarch64-apple-ios)
# The app's deployment target (Runner.xcodeproj): C code inside the core (aws-lc) is compiled for it, and the
# toolchain's default (iOS 10) lacks symbols the SDK's compiler emits (`___chkstk_darwin`).
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
for t in "${targets[@]}"; do
  echo "== antenna-mobile $t"
  # Only the static library: the crate's `cdylib` (for the Dart tests on Linux) would be linked here as a dylib with
  # nothing to link it against, and the app needs only the archive.
  CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-8}" nice -n 10 cargo rustc -p antenna-mobile --release --locked --target "$t" \
    --crate-type staticlib
  ls -l "${CARGO_TARGET_DIR:-target}/$t/release/libantenna_mobile.a"
done
