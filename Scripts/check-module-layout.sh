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
swiftc "$index/ModuleManifest.swift" "$macho/EmbedPlanner.swift" "$macho/MachO.swift" \
  "$macho/MachOWriter.swift" App/Tests/Fixtures/SyntheticMachO.swift \
  "$check/main.swift" -o "$work/write-module-fixture"

case "${1:-}" in
  --portable)
    clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all \
      -I "$index" "${common[@]}" "$check/layout.c" -o "$work/layout"
    "$work/write-module-fixture" --section "$work/reservation.bin"
    "$work/layout" "$work/reservation.bin"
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
    "$work/mapped-module"
    ;;
  *) echo 'usage: check-module-layout.sh --portable|--darwin' >&2; exit 2 ;;
esac
