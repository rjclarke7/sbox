#!/usr/bin/env bash
# Renders the sbox menu bar pane and Settings panes to PNG (Light and Dark, 2x) for design review.
# Usage: snapshot.sh [output-dir]   (default: $TMPDIR/sbox-snaps)
# It compiles SboxMenu.swift with -D SBOX_SNAPSHOT, which swaps the app's entry point for the
# harness. It never runs the sbox CLI, touches launchd or starts the broker.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="${TMPDIR:?TMPDIR must be set}"
out="${1:-$tmp/sbox-snaps}"
build="$tmp/sbox-snapshot-build"
mkdir -p "$out" "$build"

xcrun swiftc \
  -target "$(uname -m)-apple-macos13.0" \
  -parse-as-library \
  -module-cache-path "$tmp/swc" \
  -D SBOX_SNAPSHOT \
  -framework SwiftUI -framework AppKit \
  "$here/../SboxMenu.swift" "$here/main.swift" \
  -o "$build/sbox-snapshot"

"$build/sbox-snapshot" "$out"
