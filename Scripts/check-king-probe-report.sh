#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

host=App/Sources/Host
fixture=Scripts/king-probe-report-check
compiler=${CC:-clang}
flags=(-std=c11 -Wall -Wextra -Werror -fno-builtin -DSF_PROBE_GATE_FIXTURE -pthread -I "$host")

"$compiler" "${flags[@]}" "$host/KingProbeReport.c" "$host/KingProbeExecution.c" "$fixture/main.c" -o "$work/native"
"$work/native" "$work/report.txt" native

"$compiler" "${flags[@]}" \
  -Dfopen=probe_test_fopen -Dfgetc=probe_test_fgetc -Dfseek=probe_test_fseek \
  -Dfcntl=probe_test_fcntl -Dfprintf=probe_test_fprintf -Dferror=probe_test_ferror \
  -Dfflush=probe_test_fflush -Dfsync=probe_test_fsync -Dfclose=probe_test_fclose \
  -c "$host/KingProbeReport.c" -o "$work/writer.o"
"$compiler" "${flags[@]}" "$host/KingProbeExecution.c" "$fixture/main.c" "$work/writer.o" -o "$work/faults"
"$work/faults" "$work/report.txt"
