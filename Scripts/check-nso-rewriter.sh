#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test "$(uname -sm)" = 'Darwin arm64'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
nso=App/Sources/Backend/Package
check=Scripts/nso-rewriter-check
tests="$work/Tests/RewriteTests"
mkdir -p "$tests"
cp "$nso/NSO.swift" "$nso/NSORewriter.swift" "$nso/NxNativeStubs.swift" \
  App/Tests/NSORewriterTests.swift "$check/Support.swift" "$tests/"
cp "$check/main.swift" "$tests/LoaderSidecarTests.swift"
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "RewriteCheck", platforms: [.macOS(.v13)], targets: [
    .testTarget(name: "RewriteTests")
])
SWIFT
SWITCHFORGE_SYNTHETIC_REWRITE_DIR="$work" xcrun swift test --package-path "$work"

python3 Host/games/game.py header 0100CD801CE5E000 "$work/game_profile.h"
xcrun clang -std=gnu11 -O2 -Wl,-dead_strip -I "$work" "$check/loader.c" -o "$work/loader"
"$work/loader" "$work"
