#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

index=App/Sources/Backend/Modules
macho=App/Sources/Backend/MachO
clang -std=c11 -Wall -Wextra -Werror -c "$index/ModuleIndex.c" -o "$work/index.o"
swiftc -import-objc-header "$index/ModuleIndex.h" \
  "$index/ModuleManifest.swift" "$macho/EmbedPlanner.swift" "$macho/MachO.swift" \
  "$macho/MachOWriter.swift" App/Tests/Fixtures/SyntheticMachO.swift \
  Scripts/module-index-check/main.swift "$work/index.o" -o "$work/module-index-check"
"$work/module-index-check"
