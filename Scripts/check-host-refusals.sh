#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo 'Host refusal tests require native ARM64 macOS; loader.c uses the ARM64 TSD register.' >&2
  exit 1
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/switchforge-host-refusals.XXXXXX")"
trap 'rm -rf "$work"' EXIT
python3 Host/games/game.py header 0100CD801CE5E000 "$work/game_profile.h"
clang --version
clang -O1 -g -Wall -Werror -Wno-unused-function -Wno-deprecated-declarations \
  -IHost/host -I"$work" -o "$work/t_symbols" Host/host/tests/t_symbols.c \
  Host/host/module_source.c App/Sources/Backend/Modules/ModuleIndexV3.c \
  App/Sources/Backend/Modules/ModuleGateTable.c
"$work/t_symbols"
clang -O1 -Wall -Werror -Wno-unused-function -fsanitize=undefined \
  -IHost/host -I"$work" -o "$work/t_heap_size" Host/host/tests/t_heap_size.c \
  -framework CoreFoundation
"$work/t_heap_size"
echo 'PASS: production import/SVC refusal, resolver controls and heap-state regressions'
