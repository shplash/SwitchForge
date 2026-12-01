#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test "$(uname -sm)" = 'Darwin arm64'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
nso=App/Sources/Backend/Package
check=Scripts/nso-rewriter-check

xcrun swiftc -swift-version 5 "$nso/NSO.swift" "$nso/NSORewriter.swift" "$nso/NxNativeStubs.swift" \
  App/Tests/NSORewriterTests.swift "$check/Support.swift" "$check/main.swift" -o "$work/tests"
"$work/tests"
"$work/tests" --fixtures "$work"

python3 Host/games/game.py header 0100CD801CE5E000 "$work/game_profile.h"
xcrun clang -std=gnu11 -O2 -Wl,-dead_strip -I "$work" "$check/loader.c" -o "$work/loader"
"$work/loader" "$work"
