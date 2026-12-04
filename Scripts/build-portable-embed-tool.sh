#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="${1:?provide a new output directory}"
test ! -e "$output"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
image='swift@sha256:4997c0da8224b6d3b18b594ba9e6fe70ca8e68f5e29ec507f24aac05837be1e3'
docker run --rm --platform linux/arm64 -v "$PWD:/src:ro" -v "$output:/out" -w /src "$image" bash -euo pipefail -c '
  index=App/Sources/Backend/Modules
  macho=App/Sources/Backend/MachO
  clang -std=c11 -O2 -c "$index/ModuleGateTable.c" -o /out/gates.o
  swiftc -O -import-objc-header "$index/ModuleGateTable.h" \
    "$index/ModuleManifest.swift" "$macho/EmbedPlanner.swift" "$macho/MachO.swift" \
    "$macho/MachOWriter.swift" Scripts/native-embed/main.swift /out/gates.o -o /out/sf-embed
  mkdir /out/lib
  ldd /out/sf-embed > /out/runtime-dependencies.txt
  while IFS= read -r line; do
    for token in $line; do
      case "$token" in /*) cp -L "$token" /out/lib/; break ;; esac
    done
  done < /out/runtime-dependencies.txt
  for root in /usr/share/doc /usr/share/common-licenses /usr/share/swift; do
    if test -d "$root"; then printf "%s\n" "$root"; fi
  done > /out/license-paths
  tar -cf /out/runtime-licenses.tar -T /out/license-paths
  swiftc --version > /out/tool-versions
  env -i PATH=/usr/bin:/bin /out/lib/ld-linux-aarch64.so.1 --library-path /out/lib /out/sf-embed --version
  rm /out/gates.o /out/license-paths
'
cp LICENSE "$output/LICENSE-SwitchForge"
printf '%s\n' "$image" > "$output/container-image"
git rev-parse HEAD > "$output/revision"
(cd "$output" && sha256sum sf-embed lib/* runtime-licenses.tar LICENSE-SwitchForge container-image tool-versions revision runtime-dependencies.txt > sha256)
