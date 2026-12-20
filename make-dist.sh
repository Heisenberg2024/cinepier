#!/bin/bash
# Build and verify local Apple Silicon products. No publication, Developer
# ID or notarization. Only --tahoe explicitly fetches Homebrew bottles.
set -euo pipefail
cd "$(dirname "$0")"
export PYTHONDONTWRITEBYTECODE=1
DIST=dist
TAHOE=0
DMG=0
MINIMUM=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --tahoe) TAHOE=1 ;;
    --dmg) DMG=1 ;;
    --require-macos) MINIMUM="${2:?Specify a deployment target}"; shift ;;
    --output) DIST="${2:?Specify a new or existing product directory}"; shift ;;
    *) echo "Usage: bash make-dist.sh [--tahoe] [--dmg] [--require-macos VERSION] [--output DIRECTORY]" >&2; exit 2 ;;
  esac
  shift
done

# Keep both the compiler and signing work outside file-provider folders.
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/CinePierDist.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
STAGE="$(cd "$STAGE" && pwd -P)"
if [ "$TAHOE" -eq 1 ]; then
  if [ -n "${SRV_PLAYBACK_PREFIX:-}" ]; then
    echo "Choose either --tahoe or an existing SRV_PLAYBACK_PREFIX" >&2
    exit 2
  fi
  export SRV_PLAYBACK_PREFIX="$STAGE/Runtime"
  python3 script/prepare_runtime.py --tahoe "$SRV_PLAYBACK_PREFIX"
  MINIMUM="${MINIMUM:-26.0}"
elif [ -z "${SRV_PLAYBACK_PREFIX:-}" ]; then
  export SRV_PLAYBACK_PREFIX="$STAGE/Runtime"
  python3 script/prepare_runtime.py "$SRV_PLAYBACK_PREFIX"
fi

echo "==> Building (arm64 release)…"
# Omit the linker debug map as well as compiler debug info. Otherwise
# SwiftPM can retain absolute checkout and scratch paths in the app.
BUILD=(swift build --arch arm64 -c release --scratch-path "$STAGE/build" -Xswiftc -gnone -Xlinker -S)
"${BUILD[@]}"
BIN_DIR="$("${BUILD[@]}" --show-bin-path)"
APP="$STAGE/CinePier.app"
FRAMEWORKS="$APP/Contents/Frameworks"
HELPERS="$APP/Contents/Helpers"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/CinePier" "$APP/Contents/MacOS/CinePier"
cp Info.plist "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/CinePier License.txt"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/Third-Party Notices.md"

bash script/package-resources.sh "$BIN_DIR" "$APP"

echo "==> Staging arm64 dependencies, helpers and licenses…"
python3 script/bundle-libraries.py "$APP" --runtime "$SRV_PLAYBACK_PREFIX"

# --- Signing (install_name_tool invalidates signatures) -----------------

echo "==> Checking nested signatures and signing the app (ad-hoc)…"
# The runtime was signed after relocation. Preserve the exact image bytes
# identified in its inventory and used for playback testing.
for image in "$FRAMEWORKS"/*.dylib "$HELPERS"/ffmpeg "$HELPERS"/ffprobe; do
  codesign --verify --strict "$image"
done
# Strip everything codesign considers "detritus" before signing: extended
# attributes, AppleDouble sidecars (._foo), and .DS_Store files. Tools like
# sips/iconutil and plain copies can leave these behind, and codesign then
# fails with "resource fork, Finder information, or similar detritus".
echo "==> Cleaning bundle metadata…"
find "$APP" -name '._*' -delete 2>/dev/null || true
find "$APP" -name '.DS_Store' -delete 2>/dev/null || true
dot_clean -m "$APP" 2>/dev/null || true
xattr -dr com.apple.FinderInfo "$APP" 2>/dev/null || true
xattr -dr com.apple.ResourceFork "$APP" 2>/dev/null || true

if ! codesign --force --sign - "$APP" 2>"$STAGE/codesign.err"; then
  echo "error: codesign failed:"
  cat "$STAGE/codesign.err"
  echo
  echo "Remaining extended attributes (these are the likely culprit):"
  xattr -lr "$APP" | head -40
  exit 1
fi

codesign --verify --deep --strict "$APP"
echo "==> Archiving signed app…"
ditto -c -k --keepParent --norsrc "$APP" "$STAGE/CinePier.zip"

VERIFY=(python3 script/verify_dist.py "$STAGE" --smoke --mpv-headers "$SRV_PLAYBACK_PREFIX/include" --install-into "$DIST")
if [ -n "$MINIMUM" ]; then
  VERIFY+=(--require-macos "$MINIMUM")
fi
if [ "$DMG" -eq 1 ]; then
  echo "==> Creating read-only disk image…"
  mkdir "$STAGE/volume"
  ditto --norsrc "$APP" "$STAGE/volume/CinePier.app"
  ln -s /Applications "$STAGE/volume/Applications"
  hdiutil create -quiet -srcfolder "$STAGE/volume" -volname "CinePier" \
    -fs HFS+ -format UDZO "$STAGE/CinePier.dmg"
  VERIFY+=(--dmg)
fi
echo "==> Checking signature, artifacts and bundled playback tools…"
"${VERIFY[@]}"
echo "Verified local products in $DIST. Ad-hoc signature only. Website playback needs optional yt-dlp."
