#!/usr/bin/env bash
# AXI-14 multi-outstanding manager regression (no QEMU/Linux/VCS).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi14-multi-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi14_multi_outstanding_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  "$HERE/tests/axi14_multi_outstanding_tb.sv" \
  "$HERE/sv/axi_multi_outstanding_manager.sv" -o "$WORK/axi14_tb" \
  > "$WORK/build.log" 2>&1 || { tail -120 "$WORK/build.log" >&2; exit 1; }
"$WORK/axi14_tb" > "$WORK/run.log" 2>&1 || { cat "$WORK/run.log" >&2; exit 1; }
cat "$WORK/run.log"
grep -q 'AXI14_MULTI_OUTSTANDING_TEST: PASS' "$WORK/run.log"
