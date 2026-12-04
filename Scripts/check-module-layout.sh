#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

index=App/Sources/Backend/Modules
macho=App/Sources/Backend/MachO
host=App/Sources/Host
check=Scripts/module-layout-check
common=("$index/ModuleIndex.c" "$index/ModuleLayout.c")
swift=("$index/ModuleManifest.swift" "$macho/EmbedPlanner.swift" "$macho/MachO.swift" "$macho/MachOWriter.swift")
clang -std=c11 -Wall -Wextra -Werror -c "$index/ModuleGateTable.c" -o "$work/gates.o"
swiftc -import-objc-header "$index/ModuleGateTable.h" "${swift[@]}" App/Tests/Fixtures/SyntheticMachO.swift \
  "$check/main.swift" "$work/gates.o" -o "$work/write-module-fixture"

case "${1:-}" in
  --portable)
    clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all \
      -I "$index" "${common[@]}" "$check/layout.c" -o "$work/layout"
    "$work/write-module-fixture" --section "$work/reservation.bin"
    "$work/layout" "$work/reservation.bin"
    cat > "$work/main.swift" <<'SWIFT'
import XCTest

XCTMain([testCase([
    ("testRefusesPatchOffsetsBeyondThePageRoundedFile", EmbedBoundsTests.testRefusesPatchOffsetsBeyondThePageRoundedFile),
    ("testRefusesTextRoundingOverflow", EmbedBoundsTests.testRefusesTextRoundingOverflow),
    ("testCompactionKeepsTheLastDataWordEvenWhenItsTailIsZero", EmbedBoundsTests.testCompactionKeepsTheLastDataWordEvenWhenItsTailIsZero),
    ("testNamesMatchTheHostContractIncludingFullWidthSections", EmbedBoundsTests.testNamesMatchTheHostContractIncludingFullWidthSections),
])])
SWIFT
    swiftc -swift-version 5 -import-objc-header "$index/ModuleGateTable.h" "${swift[@]}" App/Tests/EmbedBoundsTests.swift "$work/main.swift" "$work/gates.o" -o "$work/embed-tests"
    "$work/embed-tests"
    ;;
  --darwin)
    test "$(uname -sm)" = 'Darwin arm64'
    python3 Host/games/game.py header 0100CD801CE5E000 "$work/game_profile.h"
    xcrun clang -std=gnu11 -O2 -Wl,-dead_strip -Wl,-headerpad,0x8000 \
      -I "$index" -I "$host" -I "$work" "${common[@]}" "$host/EmbeddedModuleMapping.c" \
      "$macho/ExecutableReservation.c" "$check/darwin.c" -o "$work/template"
    "$work/write-module-fixture" "$work/template" "$work/mapped-module"
    chmod +x "$work/mapped-module"
    xcrun codesign --force --sign - --timestamp=none "$work/mapped-module"
    xcrun codesign --verify --strict --verbose "$work/mapped-module"
    xcrun otool -l "$work/mapped-module" > "$work/load-commands"
    awk '/^ *cmd LC_SEGMENT_64$/ { segment=1; next } segment && /^ *segname / { name=$2 } segment && /^ *initprot / { if ($2 ~ /[4567]$/) print name; segment=0 }' \
      "$work/load-commands" > "$work/executable-segments"
    test "$(cat "$work/executable-segments")" = __TEXT
    printf '# %s\n' $'BUILD_ID\t0102030405060708090a0b0c0d0e0f10' $'TEXT_END\t0x1000' \
      $'PATCH_OFF\t0x2004000' $'RO_OFF\t0x4000' $'DATA_OFF\t0x8000' $'KEY_PAGE_OFF\t0x2000000' \
      $'KEY_PAGE_SIZE\t0x4000' $'KEY_K18_IDX\t4' $'KEY_KTLS_IDX\t7' $'KEY_KTLR_IDX\t11' \
      $'KEY_KGATE_IDX\t15' > "$work/main.fixups.tsv"
    : > "$work/main.gates.tsv"
    "$work/mapped-module" "$work"
    ;;
  --iphoneos)
    sdk=$(xcrun --sdk iphoneos --show-sdk-path)
    for file in "${common[@]}" "$index/ModuleGateTable.c" "$index/ModuleIndexV3.c" Host/host/module_source.c "$host/EmbeddedModuleMapping.c" "$host/EmbeddedModules.c"; do
      xcrun --sdk iphoneos clang -target arm64-apple-ios26.0 -isysroot "$sdk" -std=gnu11 \
        -Wall -Wextra -Werror -c "$file" -o "$work/$(basename "$file" .c).o"
    done
    ;;
  *) echo 'usage: check-module-layout.sh --portable|--darwin|--iphoneos' >&2; exit 2 ;;
esac
