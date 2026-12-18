#!/bin/bash
# Runs the core and player test targets. Use script/test-network.py for loopback media.
#
# Uses SwiftPM's current default build system. Build products stay outside
# the iCloud-synced repository, which avoids the extended attributes that
# previously broke test-bundle signing. `-Xswiftc -gnone` also skips the
# debug-symbol/dsymutil step some Macs block.
set -euo pipefail
cd "$(dirname "$0")"
# Homebrew's keg-only libarchive is referenced by mpv.pc.
export PKG_CONFIG_PATH="/opt/homebrew/opt/libarchive/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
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

swift test --scratch-path "$SCRATCH" -Xswiftc -gnone
