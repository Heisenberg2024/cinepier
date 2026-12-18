#!/bin/bash
# Builds a self-contained, shareable SuperResVideoPlayer.app:
#  - release build of the Swift package
#  - libmpv and its entire dependency tree copied into Contents/Frameworks
#    with install names rewritten to @rpath (so nothing from /opt/homebrew
#    is needed on the recipient's machine)
#  - ffmpeg + ffprobe bundled into Contents/Helpers (used for MKV subtitle
#    audio extraction and export repackaging), with their deps bundled too
#  - everything ad-hoc code signed, zipped for sharing
#
# Package the Apple Silicon slice and record actual per-binary system
# requirements. No Developer ID or notarization is implied.
# Usage: bash make-dist.sh
set -euo pipefail
cd "$(dirname "$0")"
# Homebrew's keg-only libarchive is referenced by mpv.pc.
export PKG_CONFIG_PATH="/opt/homebrew/opt/libarchive/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

echo "==> Building (release)…"
# -gnone skips the dsymutil step some Macs block (see make-app.sh); a
# shipped binary doesn't need a dSYM anyway.
# Build artefacts go OUTSIDE the project folder.
#
# This repo lives in an iCloud-synced directory (Desktop & Documents), whose
# file provider continuously re-attaches xattrs to anything created there.
# codesign then refuses with "resource fork, Finder information, or similar
# detritus not allowed" — a race that can't be won in-place. /tmp isn't
# managed by the file provider, so builds there stay clean. This also keeps
# multi-GB build products from being uploaded to iCloud.
SCRATCH="${TMPDIR:-/tmp}"
SCRATCH="${SCRATCH%/}/SuperResVideoPlayer-build"   # TMPDIR ends in "/" on macOS
mkdir -p "$SCRATCH"

swift build --arch arm64 -c release --scratch-path "$SCRATCH" -Xswiftc -gnone

# Ask SwiftPM where the products are — the layout differs between build
# systems and the default has changed between toolchains.
BIN_DIR="$(swift build --arch arm64 -c release --scratch-path "$SCRATCH" -Xswiftc -gnone --show-bin-path)"
BIN="$BIN_DIR/SuperResVideoPlayer"
BUNDLE_SRC="$BIN_DIR/SuperResVideoPlayer_SuperResVideoPlayer.bundle"
DIST=dist
REPO="$PWD"

# IMPORTANT: stage and sign OUTSIDE the repo.
# If the project lives in an iCloud-synced folder (Desktop & Documents), the
# file provider continuously re-attaches xattrs (com.apple.fileprovider.fpfs,
# com.apple.FinderInfo) to anything created there. codesign then refuses the
# bundle with "resource fork, Finder information, or similar detritus not
# allowed", and clearing the attributes is a race you can't win. /tmp isn't
# managed by the file provider, so the bundle stays clean.
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/SuperResVideoPlayerDist.XXXXXX")"
DIST_NEXT="$REPO/.dist.new.$$"
DIST_PREVIOUS="$REPO/.dist.previous.$$"
cleanup() {
  rm -rf "$STAGE" "$DIST_NEXT"
  if [ -d "$DIST_PREVIOUS" ] && [ ! -e "$REPO/$DIST" ]; then
    mv "$DIST_PREVIOUS" "$REPO/$DIST"
  fi
}
trap cleanup EXIT
APP="$STAGE/SuperResVideoPlayer.app"
FRAMEWORKS="$APP/Contents/Frameworks"
HELPERS="$APP/Contents/Helpers"
LICENSES="$APP/Contents/Resources/Licenses"
HOMEBREW_LICENSES="$LICENSES/Homebrew"
FORMULA_MANIFEST="$LICENSES/Homebrew-Formulae.tsv"

rm -rf "$DIST_NEXT" "$DIST_PREVIOUS"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$FRAMEWORKS" "$HELPERS" "$LICENSES"

cp "$BIN" "$APP/Contents/MacOS/SuperResVideoPlayer"
cp Info.plist "$APP/Contents/Info.plist"
if [ -d "$BUNDLE_SRC" ]; then
  cp -R "$BUNDLE_SRC" "$APP/Contents/Resources/"
fi

# --- Third-party notices ----------------------------------------------
# Binary distributions include GPL-enabled Homebrew builds. Ship the exact
# license texts installed with the two primary projects and a source notice.
guarded_copy_license() {
  local source="$1"
  local destination="$2"
  if [ ! -f "$source" ]; then
    echo "error: required third-party license missing: $source"
    exit 1
  fi
  cp "$source" "$destination"
}

# Record the exact installed formula, declared SPDX license, upstream source,
# and any license/notice files Homebrew installed at the formula root. This is
# also called while walking dylib dependencies, so transitive libraries are
# documented instead of only mpv and FFmpeg themselves.
record_formula_notice() {
  local formula="$1" version="$2"
  local prefix recipe destination metadata license homepage source checksum revision file
  prefix="$CELLAR/$formula/$version"
  recipe="$prefix/.brew/$formula.rb"
  [ -f "$recipe" ] || { echo "Missing installed recipe for $formula $version" >&2; exit 1; }
  destination="$HOMEBREW_LICENSES/$formula-$version"
  [ ! -d "$destination" ] || return 0
  mkdir -p "$destination"

  metadata="$(brew info --json=v2 "$formula")"
  license="$(printf '%s' "$metadata" | jq -r '.formulae[0].license // "unspecified"')"
  homepage="$(printf '%s' "$metadata" | jq -r '.formulae[0].homepage // ""')"
  # Today’s brew info may already point at a different release. Read
  # immutable source coordinates from the installed recipe as plain text.
  source="$(awk -F'"' '/^  bottle do/ {exit} /^ +url "https?:/ {print $2; exit}' "$recipe")"
  checksum="$(awk -F'"' '/^  bottle do/ {exit} /^ +sha256 "/ {print $2; exit}' "$recipe")"
  revision="$(awk -F'"' '/^  bottle do/ {exit} /^ +revision: "/ {print $2; exit}' "$recipe")"
  if [ -z "$source" ] || [ -z "$checksum$revision" ]; then
    echo "Cannot identify source of $formula $version in its installed recipe" >&2
    exit 1
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$formula" "$version" "$license" "$homepage" "$source" "$checksum" "$revision" >> "$FORMULA_MANIFEST"

  while IFS= read -r file; do
    cp "$file" "$destination/$(basename "$file")"
  done < <(find "$prefix" -maxdepth 1 -type f \( \
    -iname 'LICENSE*' -o -iname 'COPYING*' -o -iname 'NOTICE*' \
    -o -iname 'COPYRIGHT*' \) -print)
}

if [ ! -f THIRD_PARTY_NOTICES.md ]; then
  echo "error: THIRD_PARTY_NOTICES.md is required for binary distribution"
  exit 1
fi
if [ ! -f LICENSE ]; then
  echo "error: LICENSE is required for binary distribution"
  exit 1
fi
cp LICENSE "$APP/Contents/Resources/SuperResVideoPlayer License.txt"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/Third-Party Notices.md"
mkdir -p "$HOMEBREW_LICENSES"
printf 'formula\tinstalled-version\tdeclared-license\thomepage\tsource-url\tsource-sha256\tsource-revision\n' > "$FORMULA_MANIFEST"

MPV_PREFIX="$(brew --prefix mpv)"
FFMPEG_PREFIX="$(brew --prefix ffmpeg)"
guarded_copy_license "$MPV_PREFIX/LICENSE.GPL" "$LICENSES/mpv-GPL.txt"
guarded_copy_license "$MPV_PREFIX/LICENSE.LGPL" "$LICENSES/mpv-LGPL.txt"
guarded_copy_license "$FFMPEG_PREFIX/LICENSE.md" "$LICENSES/FFmpeg-LICENSE.md"
for license in COPYING.GPLv2 COPYING.GPLv3 COPYING.LGPLv2.1 COPYING.LGPLv3; do
  guarded_copy_license "$FFMPEG_PREFIX/$license" "$LICENSES/FFmpeg-$license.txt"
done

# --- App icon ----------------------------------------------------------
# Build AppIcon.icns from the 1024px master (no Xcode asset catalog needed).
if [ -f AppIcon.png ]; then
  echo "==> Building app icon…"
  ICONSET="$STAGE/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for sz in 16 32 128 256 512; do
    sips -z $sz $sz AppIcon.png --out "$ICONSET/icon_${sz}x${sz}.png"     > /dev/null 2>&1
    sips -z $((sz*2)) $((sz*2)) AppIcon.png --out "$ICONSET/icon_${sz}x${sz}@2x.png" > /dev/null 2>&1
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  rm -rf "$ICONSET"
else
  echo "warning: AppIcon.png missing — the app will use the generic icon"
fi

# Use the helpers from the same keg as the license manifest.
for tool in ffmpeg ffprobe; do
  cp "$FFMPEG_PREFIX/bin/$tool" "$HELPERS/$tool"
  chmod u+w "$HELPERS/$tool"
done

echo "==> Collecting and checking library dependencies…"
python3 script/bundle-libraries.py "$APP" --embed "$STAGE/formulae"
CELLAR="$(brew --cellar)"
while read -r formula version; do
  record_formula_notice "$formula" "$version"
done < "$STAGE/formulae"

# --- Signing (install_name_tool invalidates signatures) -----------------

echo "==> Code signing (ad-hoc)…"
for lib in "$FRAMEWORKS"/*.dylib; do
  [ -f "$lib" ] && codesign --force --sign - "$lib" > /dev/null 2>&1
done
for tool in "$HELPERS"/*; do
  [ -f "$tool" ] && codesign --force --sign - "$tool" > /dev/null 2>&1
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

echo "==> Verifying…"
codesign --verify --deep --strict "$APP"
echo "    signature OK"
"$HELPERS/ffmpeg" -version > "$STAGE/ffmpeg-version.txt"
"$HELPERS/ffprobe" -version > "$STAGE/ffprobe-version.txt"

# Zip from the clean staging area (so the archive carries no file-provider
# metadata), then assemble the next dist directory beside the current one.
# Only swap it into place after every copy succeeds, preserving a previously
# working release if any earlier build/sign/verification step fails.
echo "==> Zipping…"
ditto -c -k --keepParent --norsrc "$APP" "$STAGE/SuperResVideoPlayer.zip"

mkdir -p "$DIST_NEXT"
cp "$STAGE/SuperResVideoPlayer.zip" "$DIST_NEXT/"
# A copy of the signed app for local testing. (Copying it back into an
# iCloud-synced folder may re-attach xattrs; that's harmless for running it,
# and the zip above is the artifact you actually distribute.)
ditto "$APP" "$DIST_NEXT/SuperResVideoPlayer.app"

if [ -e "$DIST" ]; then
  mv "$DIST" "$DIST_PREVIOUS"
fi
mv "$DIST_NEXT" "$DIST"
rm -rf "$DIST_PREVIOUS"

echo ""
echo "Done:"
echo "  $DIST/SuperResVideoPlayer.app   <- for local testing"
echo "  $DIST/SuperResVideoPlayer.zip   <- local archive"
echo ""
echo "Local ad-hoc signature only. Follow macOS security prompts."
echo "Check Contents/Resources/Licenses/MachO-Minimums.tsv for dependency requirements."
echo "Website extraction requires a separately installed yt-dlp."
