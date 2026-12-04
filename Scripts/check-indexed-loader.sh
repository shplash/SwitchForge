#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Scripts/indexed-loader-check/check-remap.py
if [[ "$(uname -sm)" != 'Darwin arm64' ]]; then
  printf '%s\n' 'UNSUPPORTED: indexed-loader integration requires native arm64 Darwin, Xcode Swift tools and codesign' >&2
  exit 69
fi
if [[ "$(getconf PAGESIZE)" != 16384 ]]; then
  printf '%s\n' 'UNSUPPORTED: indexed-loader integration requires 16-KiB host pages' >&2
  exit 69
fi
for tool in xcrun python3; do command -v "$tool" >/dev/null; done
for tool in swiftc clang codesign otool; do xcrun --find "$tool" >/dev/null; done
for name in "${!DM_@}"; do unset "$name"; done
work=$(mktemp -d /tmp/switchforge-indexed-loader.XXXXXX)
trap 'status=$?; printf "Indexed-loader evidence retained at %s (exit %s)\n" "$work" "$status"; exit "$status"' EXIT
mkdir -p "$work/stage" "$work/empty"
index=App/Sources/Backend/Modules
macho=App/Sources/Backend/MachO
nso=App/Sources/Backend/Package
check=Scripts/indexed-loader-check
git rev-parse HEAD > "$work/revision"
xcrun swiftc --version > "$work/tool-versions"
xcrun clang --version >> "$work/tool-versions"
uname -a >> "$work/tool-versions"
bash Scripts/build-x18-producer.sh macosx
library="$PWD/Producer/lib/macosx/arm64"
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -parse-as-library \
  -import-objc-header Producer/include/sf_x18.h -L "$library" -lswitchforge_x18 -liconv \
  -framework Security -framework CoreFoundation -framework SystemConfiguration \
  "$nso/NSO.swift" "$nso/KingX18Safety.swift" "$nso/NSORewriter.swift" "$nso/NxNativeStubs.swift" "$nso/NSORewriteArtifacts.swift" "$nso/X18Producer.swift" \
  "$check/StagingSupport.swift" "$check/Stage.swift" -o "$work/stage-rewrite"
python3 "$check/fixtures.py" "$work"
"$work/stage-rewrite" "$work" > "$work/stage.log" 2>&1 || { cat "$work/stage.log"; exit 1; }
xcrun --sdk macosx clang -mmacosx-version-min=13.0 -std=c11 \
  -c "$index/ModuleGateTable.c" -o "$work/gates.o"
xcrun --sdk macosx swiftc -target arm64-apple-macosx13.0 -import-objc-header "$index/ModuleIndex.h" \
  "$index/ModuleManifest.swift" "$macho/EmbedPlanner.swift" "$macho/MachO.swift" \
  "$macho/MachOWriter.swift" "$check/main.swift" "$work/gates.o" -o "$work/producer"
python3 Host/games/game.py header 0100CD801CE5E000 "$work/game_profile.h"
xcrun --sdk macosx clang -mmacosx-version-min=13.0 -std=gnu11 -O2 -Wl,-dead_strip -I "$work" \
  "$check/loader.c" "$check/X18Canary.S" Host/host/entry.S \
  "$index/ModuleIndexV3.c" "$index/ModuleGateTable.c" \
  Host/host/module_source.c "$macho/ExecutableReservation.c" -o "$work/template"
"$work/producer" write "$work/rewrite-nxnative" "$work/template" "$work/loader" | tee "$work/producer.log"
chmod 755 "$work/loader"
xcrun codesign --force --sign - --timestamp=none "$work/loader" > "$work/sign.log" 2>&1
xcrun codesign --verify --strict --verbose "$work/loader" >> "$work/sign.log" 2>&1
xcrun otool -l "$work/loader" > "$work/load-commands"
"$work/producer" verify "$work/rewrite-nxnative" "$work/loader" | tee "$work/signed-sections.log"
shasum -a 256 "$work/loader" "$work/rewrite-nxnative/main."* > "$work/sha256"
set +e
"$work/loader" "$work/empty" "$work/rewrite-nxnative/main.patched.bin" > "$work/runtime.log" 2>&1
status=$?
set -e
cat "$work/runtime.log"
if (( status != 0 )); then
  if python3 -c 'import pathlib,sys; s=pathlib.Path(sys.argv[1]).read_text(); sys.exit(not ("permissions after vm_remap" in s or "vm_remap src=" in s or "failed to reserve" in s or "vm_remap" in s and "failed:" in s or "key page mprotect" in s or "maximum protection" in s))' "$work/runtime.log"; then
    printf '%s\n' 'PLATFORM_MAPPING_FAILURE: real Darwin mapping/protection refused; validation was not bypassed' >&2
  else
    printf '%s\n' 'INTEGRATION_FAILURE: inspect runtime.log; no guest execution or validation bypass' >&2
  fi
  exit "$status"
fi
