#!/bin/bash
# Builds an unsigned FLACPlayer.ipa for Sideloadly / AltStore / SideStore,
# which re-sign it with your Apple ID and refresh it before the 7 days run out.
# Run from anywhere:  ./scripts/make-ipa.sh
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="build/ipa"
rm -rf "$OUT"
mkdir -p "$OUT/Payload"

xcodebuild \
  -project "flac player.xcodeproj" \
  -target "flac player" \
  -configuration Release \
  -sdk iphoneos \
  SYMROOT="$PWD/$OUT/sym" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build | tail -5

cp -R "$OUT/sym/Release-iphoneos/flac player.app" "$OUT/Payload/"
(cd "$OUT" && zip -qry FLACPlayer.ipa Payload)
echo "Built: $PWD/$OUT/FLACPlayer.ipa"
