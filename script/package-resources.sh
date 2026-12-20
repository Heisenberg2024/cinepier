#!/bin/bash
# Share the same SwiftPM resources and icon sizes between both macOS builds.
set -euo pipefail
BIN_DIR="${1:?Missing SwiftPM products directory}"
APP="${2:?Missing app bundle}"
RESOURCES="$APP/Contents/Resources"
BUNDLE="$RESOURCES/CinePier_CinePier.bundle"
cp -R "$BIN_DIR/CinePier_CinePier.bundle" "$RESOURCES/"

# macOS reads permission prompts from the main bundle, separately from
# SwiftUI strings in the SwiftPM target. English is in the main Info.plist.
mkdir -p "$RESOURCES/zh-Hans.lproj"
cp "$BUNDLE/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" "$RESOURCES/zh-Hans.lproj/"

# SwiftPM derives the resource identifier from the checkout directory.
# Only edit the staged copy, and renew its signature before signing the app.
if [ -f "$BUNDLE/Contents/Info.plist" ]; then
  ID="$(plutil -extract CFBundleIdentifier raw -o - "$APP/Contents/Info.plist")"
  plutil -replace CFBundleIdentifier -string "$ID.resources" "$BUNDLE/Contents/Info.plist"
  codesign --force --sign - "$BUNDLE"
fi

MASTER="$(dirname "$0")/../AppIcon.png"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/CinePierIcon.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
ICONSET="$WORK/AppIcon.iconset"
mkdir "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$MASTER" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" "$MASTER" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$RESOURCES/AppIcon.icns"
