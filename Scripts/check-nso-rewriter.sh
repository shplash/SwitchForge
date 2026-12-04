#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test "$(uname -sm)" = 'Darwin arm64'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
nso=App/Sources/Backend/Package
check=Scripts/nso-rewriter-check
tests="$work/Tests/RewriteTests"
mkdir -p "$tests" "$work/signed-sidecars"
bash Scripts/build-x18-producer.sh macosx
library="$PWD/Producer/lib/macosx/$(uname -m)"
cp "$nso/NSO.swift" "$nso/KingX18Safety.swift" "$nso/NSORewriter.swift" "$nso/NxNativeStubs.swift" "$nso/NSORewriteArtifacts.swift" "$nso/X18Producer.swift" \
  App/Tests/NSORewriterTests.swift App/Tests/X18ProducerTests.swift "$check/Support.swift" "$tests/"
cp App/Sources/Backend/MachO/{EmbedPlanner,MachO,MachOWriter}.swift App/Sources/Backend/Modules/ModuleManifest.swift "$tests/"
mkdir -p "$work/CProducer/include"
cp Producer/include/sf_x18.h App/Sources/Backend/Modules/ModuleIndexV3.h App/Sources/Backend/Modules/ModuleGateTable.h "$work/CProducer/include/"
cp App/Sources/Backend/Modules/ModuleIndexV3.c App/Sources/Backend/Modules/ModuleGateTable.c "$work/CProducer/"
printf '%s\n' '#include "sf_x18.h"' '#include "ModuleIndexV3.h"' '#include "ModuleGateTable.h"' > "$work/CProducer/include/SFX18Producer.h"
cp "$check/main.swift" "$tests/LoaderSidecarTests.swift"
cat > "$work/Package.swift" <<SWIFT
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "RewriteCheck", platforms: [.macOS(.v13)], targets: [
    .target(name: "SFX18Producer", path: "CProducer", linkerSettings: [.unsafeFlags(["-L$library", "-lswitchforge_x18", "-liconv", "-framework", "Security", "-framework", "CoreFoundation", "-framework", "SystemConfiguration"])]),
    .testTarget(name: "RewriteTests", dependencies: ["SFX18Producer"])
])
SWIFT
SWITCHFORGE_SYNTHETIC_REWRITE_DIR="$work" xcrun swift test --package-path "$work"

# This fixture uses NxNative's named sections, not the app's DMMODIDX reader.
# Independently expect the two exact file geometries; don't infer slice bounds
# from the headers the test is meant to check. Both x pieces are in __TEXT.
for name in main sdk; do
  patch=131072
  if [[ "$name" == sdk ]]; then patch=49152; fi
  stem="$work/rewrite-nxnative/$name"
  test "$(wc -c < "$stem.patched.bin" | tr -d '[:space:]')" = "$((patch + 16384))"
  cat >> "$work/pieces.S" <<ASM
.section __TEXT,__dm${name}x0,regular,no_dead_strip
.p2align 14
.incbin "$stem.patched.bin", 0, 16384
.section __DM${name}W,__img,regular,no_dead_strip
.p2align 14
.incbin "$stem.patched.bin", 16384, $((patch - 16384))
.section __TEXT,__dm${name}x1,regular,no_dead_strip
.p2align 14
.incbin "$stem.patched.bin", $patch, 16384
.section __TEXT,__${name}_fixups,regular,no_dead_strip
.incbin "$stem.fixups.tsv"
.section __TEXT,__${name}_gates,regular,no_dead_strip
.incbin "$stem.gates.tsv"
ASM
done

python3 Host/games/game.py header 0100CD801CE5E000 "$work/game_profile.h"
xcrun --sdk macosx clang -std=gnu11 -O2 -Wl,-dead_strip -I "$work" \
  -Wl,-segprot,__DMmainW,rw,rw -Wl,-segprot,__DMsdkW,rw,rw \
  "$check/loader.c" App/Sources/Backend/Modules/ModuleIndexV3.c \
  App/Sources/Backend/Modules/ModuleGateTable.c Host/host/module_source.c \
  "$work/pieces.S" -o "$work/loader"
xcrun codesign --force --sign - --timestamp=none "$work/loader"
xcrun codesign --verify --strict --verbose "$work/loader"
xcrun otool -l "$work/loader" > "$work/load-commands"
awk '/^ *cmd LC_SEGMENT_64$/ { segment=1; next } segment && /^ *segname / { name=$2 } segment && /^ *initprot / { if ($2 ~ /[4567]$/) print name; segment=0 }' \
  "$work/load-commands" > "$work/executable-segments"
test "$(cat "$work/executable-segments")" = __TEXT
"$work/loader" "$work/signed-sidecars"
