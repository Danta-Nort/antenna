#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Runner's "Embed Share Extension" build phase (T-35): the share extension goes into the app only when ANTENNA_SHARE is
# 1 (ios/archive.sh `ANTENNA_SHARE=1`, or on an xcodebuild command line). A copy phase cannot be switched by a setting,
# so this script does the embedding: before the app is signed, the extension (signed by its own target with its own
# profile) is copied into PlugIns. With the switch off, any copy a previous build left is removed and the app is
# exactly the app without it. The extension's product is a symlink in an archive build (its SKIP_INSTALL product lives
# in UninstalledProducts): `src/.` copies what the link points to.
set -eu
dst="$TARGET_BUILD_DIR/$PLUGINS_FOLDER_PATH/AntennaShare.appex"
if [ "${ANTENNA_SHARE:-0}" != 1 ]; then
  rm -rf "$dst"
  echo "share extension: off (ANTENNA_SHARE=${ANTENNA_SHARE:-0})"
  exit 0
fi
src="$BUILT_PRODUCTS_DIR/AntennaShare.appex"
[ -d "$src/" ] || { echo "error: $src was not built" >&2; exit 1; }
rm -rf "$dst"
mkdir -p "$dst"
cp -R "$src/." "$dst/"
echo "share extension: embedded in $PLUGINS_FOLDER_PATH"
