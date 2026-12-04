#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

index=App/Sources/Backend/Modules
macho=App/Sources/Backend/MachO
clang -std=c11 -Wall -Wextra -Werror -c "$index/ModuleIndex.c" -o "$work/index.o"
clang -std=c11 -Wall -Wextra -Werror -c "$index/ModuleGateTable.c" -o "$work/gates.o"
swiftc -import-objc-header "$index/ModuleIndex.h" \
  "$index/ModuleManifest.swift" "$macho/EmbedPlanner.swift" "$macho/MachO.swift" \
  "$macho/MachOWriter.swift" App/Tests/Fixtures/SyntheticMachO.swift \
  Scripts/module-index-check/main.swift "$work/index.o" "$work/gates.o" -o "$work/module-index-check"
"$work/module-index-check"
clang -std=c11 -Wall -Wextra -Werror -I "$index" \
  "$index/ModuleIndexV3.c" "$index/ModuleIndexV3Write.c" \
  Scripts/module-index-v3-check/main.c -o "$work/module-index-v3-check"
"$work/module-index-v3-check"
clang -std=c11 -Wall -Wextra -Werror -I "$index" \
  "$index/ModuleIndexV3.c" "$index/ModuleIndexV3Write.c" "$index/ModuleGateTable.c" \
  Host/host/module_source.c Scripts/module-source-check/main.c -o "$work/module-source-check"
"$work/module-source-check"
swiftc -import-objc-header "$index/ModuleIndex.h" \
  "$index/ModuleManifest.swift" "$macho/EmbedPlanner.swift" "$macho/MachO.swift" \
  "$macho/MachOWriter.swift" Scripts/producer-check/main.swift "$work/gates.o" -o "$work/producer-check"
"$work/producer-check" "$work/produced"
"$work/module-source-check" "$work/produced/dmcode.bin" "$work/produced/dmmeta.bin"
