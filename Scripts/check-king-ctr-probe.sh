#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
${CC:-clang} -std=c11 -Wall -Wextra -Werror -I App/Sources/Backend/Modules \
  Scripts/king-ctr-probe-check.c App/Sources/Backend/Modules/KingCTRProbe.c -o "$work/check"
"$work/check"
if [[ "${1:-}" == "--darwin" ]]; then
  test "$(uname -sm)" = 'Darwin arm64'
  clang -Wall -Wextra -Werror -I App/Sources/Host Scripts/king-canary-check.c \
    App/Sources/Host/KingProbeCanary.S -o "$work/canary"
  codesign --force --sign - "$work/canary"
  "$work/canary"
fi
