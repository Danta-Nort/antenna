#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Builds the embedded core (crates/antenna-mobile, D-152) as the shared library the Android app loads
# (`libantenna_mobile.so`, opened by lib/phone/main_phone.dart) and puts it where Gradle packs it:
# android/app/src/main/jniLibs/<abi>/. Release, stripped. Needs the Android NDK and
# `rustup target add aarch64-linux-android`. Run before `flutter build apk`.
#   ANDROID_HOME=/opt/android-sdk apps/antenna_desktop/android/build-core.sh [--tests] [aarch64-linux-android|x86_64-linux-android]…
# --tests: the crate's own tests for the target instead (copied to android/build-tests/<target>/antenna_mobile_tests),
# to run on a device or an emulator: `adb push` it to /data/local/tmp and run it there with TMPDIR=/data/local/tmp.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/opt/android-sdk}}"
ndk="${ANDROID_NDK_HOME:-$(ls -d "$sdk"/ndk/* | sort -V | tail -1)}"
bin="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"
[ -d "$bin" ] || bin="$ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin"
# The app's minSdk (android/app/build.gradle.kts): C code inside the core (aws-lc, SQLCipher) is compiled for it.
api="${ANDROID_API:-29}"
tests=0
if [ "${1:-}" = "--tests" ]; then tests=1; shift; fi
targets=("$@")
[ ${#targets[@]} -gt 0 ] || targets=(aarch64-linux-android)
for t in "${targets[@]}"; do
  case "$t" in
    aarch64-linux-android) abi=arm64-v8a ;;
    x86_64-linux-android) abi=x86_64 ;;
    *) echo "unknown target $t" >&2; exit 2 ;;
  esac
  u="$(echo "$t" | tr 'a-z-' 'A-Z_')"
  l="$(echo "$t" | tr '-' '_')"
  export "CARGO_TARGET_${u}_LINKER=$bin/$t$api-clang"
  export "CC_$l=$bin/$t$api-clang" "CXX_$l=$bin/$t$api-clang++" "AR_$l=$bin/llvm-ar" "RANLIB_$l=$bin/llvm-ranlib"
  export ANDROID_NDK_HOME="$ndk" ANDROID_NDK_ROOT="$ndk"
  echo "== antenna-mobile $t (API $api, NDK $(basename "$ndk"))"
  if [ "$tests" = 1 ]; then
    exe="$(CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-8}" nice -n 10 cargo test -p antenna-mobile --release --locked \
      --target "$t" --no-run --message-format=json 2>/dev/null |
      python3 -c 'import json,sys
for l in sys.stdin:
    m = json.loads(l)
    if m.get("reason") == "compiler-artifact" and m.get("profile", {}).get("test") and m.get("executable"):
        print(m["executable"])' | tail -1)"
    [ -n "$exe" ] || { echo "no test binary for $t" >&2; exit 1; }
    mkdir -p "$here/build-tests/$t"
    "$bin/llvm-strip" --strip-unneeded -o "$here/build-tests/$t/antenna_mobile_tests" "$exe"
    ls -l "$here/build-tests/$t/antenna_mobile_tests"
    continue
  fi
  # Only the shared library: Android loads the core with System.loadLibrary / dlopen, not by static linking.
  CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-8}" nice -n 10 cargo rustc -p antenna-mobile --release --locked --target "$t" \
    --crate-type cdylib
  out="$here/app/src/main/jniLibs/$abi"
  mkdir -p "$out"
  "$bin/llvm-strip" --strip-unneeded -o "$out/libantenna_mobile.so" "${CARGO_TARGET_DIR:-target}/$t/release/libantenna_mobile.so"
  ls -l "$out/libantenna_mobile.so"
done
